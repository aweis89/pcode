import AppKit
import SwiftUI
import UniformTypeIdentifiers

private func browserProjectName(_ path: String?) -> String {
    guard let path else { return "Other" }
    return URL(fileURLWithPath: path).lastPathComponent
}

/// The registry supplies recency order. Keep it within each priority tier.
struct PCodeBrowserTabOrder {
    let sessionID: UUID?
    let projectPath: String?

    func priority(sessionID: UUID?, projectPath: String?) -> Int {
        if let sessionID, sessionID == self.sessionID { return 0 }
        if let projectPath, projectPath == self.projectPath { return 1 }
        return 2
    }

    static func projects(_ known: [String], including assigned: [String]) -> [String] {
        var seen = Set<String>()
        return (known + assigned).filter { seen.insert($0).inserted }
    }
}

/// Use the Sessions folder order and tag groups, but never its disclosure state.
struct PCodeBrowserProjectTree {
    let active: [String]
    let inactive: [PCodeInactiveFolders.TagGroup]
    let targets: [String]
    private let names: [String: String]
    private let activePaths: Set<String>

    init(groups: [PCodeProjectGroup], assigned: [String], current: String?, populated: Set<String>,
         showAll: Bool, searching: Bool, tag: (String) -> String?) {
        let paths = PCodeBrowserTabOrder.projects(groups.map(\.path), including: assigned + [current].compactMap { $0 })
        let activePaths = Set(groups.filter(\.isActive).map(\.path))
        self.activePaths = activePaths
        let leading = paths.filter(activePaths.contains)
        let trailing = PCodeInactiveFolders.grouped(paths.filter { !activePaths.contains($0) }, tag: tag)
        targets = leading + trailing.flatMap(\.paths)
        names = Dictionary(groups.map { ($0.path, $0.name) }, uniquingKeysWith: { first, _ in first })
        func visible(_ path: String) -> Bool {
            populated.contains(path) || (!searching && (showAll || path == current))
        }
        active = leading.filter(visible)
        inactive = trailing.compactMap { group in
            let shown = group.paths.filter(visible)
            return shown.isEmpty ? nil : .init(tag: group.tag, paths: shown)
        }
    }

    func name(_ path: String?) -> String {
        guard let path else { return "Unsorted" }
        return names[path] ?? browserProjectName(path)
    }

    struct Selection: Equatable {
        let id: UUID?
        let path: String?
        let pinned: Bool
        let revealID: UUID

        func folderToFollow(from previous: Selection, current: String?) -> String? {
            previous.revealID != revealID && path != current ? current : nil
        }
    }

    struct Disclosure {
        var collapsed: Set<String?> = []
        var inactiveCollapsed = false

        mutating func reveal(_ path: String?, in tree: PCodeBrowserProjectTree) {
            collapsed.remove(path)
            if let path, !tree.activePaths.contains(path) {
                inactiveCollapsed = false
            }
        }
    }
}

/// The default Tabs view: loose tabs, then the user's folders, then tabs connected to
/// each session. Newest first, by opening order, so a tab never moves because you used it.
struct PCodeBrowserTabList {
    struct Group {
        let key: String
        let name: String
        let entries: [PCodeBrowserEntry]
    }

    let loose: [PCodeBrowserEntry]
    let folders: [Group]
    let sessions: [Group]

    init(_ entries: [PCodeBrowserEntry]) {
        let sorted = entries.sorted { $0.order > $1.order }
        loose = sorted.filter { Self.key(for: $0) == nil }
        let foldered = Dictionary(grouping: sorted.filter { $0.folder != nil }) { $0.folder ?? "" }
        folders = foldered.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map {
            Group(key: Self.folderKey($0), name: $0, entries: foldered[$0] ?? [])
        }
        var sessionOrder: [UUID] = []
        var bySession: [UUID: [PCodeBrowserEntry]] = [:]
        for entry in sorted where entry.folder == nil {
            guard let id = entry.sessionID else { continue }
            if bySession[id] == nil { sessionOrder.append(id) }
            bySession[id, default: []].append(entry)
        }
        sessions = sessionOrder.map { id in
            let members = bySession[id] ?? []
            return Group(key: "session:\(id.uuidString)", name: members.first?.sessionName ?? "Session", entries: members)
        }
    }

    var groupKeys: [String] { (folders + sessions).map(\.key) }

    /// Top-to-bottom rows a Shift-click range can cover; collapsed groups hide theirs.
    func visibleIDs(collapsed: Set<String>) -> [UUID] {
        loose.map(\.id) + (folders + sessions).filter { !collapsed.contains($0.key) }.flatMap { $0.entries.map(\.id) }
    }

    static func folderKey(_ name: String) -> String { "folder:\(name)" }

    /// A folder is the user's choice, so it wins over a session connection.
    static func key(for entry: PCodeBrowserEntry) -> String? {
        if let folder = entry.folder { return folderKey(folder) }
        return entry.sessionID.map { "session:\($0.uuidString)" }
    }
}

@MainActor
struct PCodeBrowserNavigator: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let selectedID: UUID?
    @State private var query = ""
    @State private var dropTarget: String?
    @State private var selection = PCodeBrowserTabSelection()

    @ObservedObject private var profiles = PCodeProfileStore.shared
    @State private var disclosure = PCodeBrowserProjectTree.Disclosure()
    @State private var collapsedGroups: Set<String> = []
    @AppStorage("browser.showAllProjects") private var showAll = false
    @AppStorage("browser.groupByProject") private var byProject = false

    /// What every row needs to resolve a click, drag or menu against the selection.
    private struct Rows {
        let tree: PCodeBrowserProjectTree
        /// Top-to-bottom rows on screen, for Shift ranges.
        let visible: [UUID]
        /// `visible` then every tab, so hidden selected tabs keep a stable position.
        let order: [UUID]
    }

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !search.isEmpty
        let space = registry.activeSpaceID
        // Favourites live in their grid; other spaces' tabs stay out of sight.
        let inSpace = registry.entries.filter { $0.favoriteID == nil && $0.belongs(to: space) }
        let matches = inSpace.filter { search.isEmpty || $0.matches(search) }
        let closedPins = registry.dormant.filter {
            ($0.spaceID ?? space) == space && (search.isEmpty || $0.matches(search))
        }
        // Projects keeps recency for pins; the Tabs view never moves a tab because you used it.
        let pins = matches.filter(\.pinned)
        let pinned = byProject ? pins : pins.sorted { $0.order > $1.order }
        let pinnedItems = PCodeBrowserPinnedItem.merge(pinned, closedPins, byOrder: !byProject)
        let rest = matches.filter { !$0.pinned }
        let groups = Dictionary(grouping: rest, by: \.projectPath)
        let list = PCodeBrowserTabList(rest)
        let selected = registry.entries.first { $0.id == selectedID }
        let selectionState = PCodeBrowserProjectTree.Selection(
            id: selected?.id, path: selected?.projectPath, pinned: selected?.pinned ?? false,
            revealID: workspace.browserRevealID)
        let tree = PCodeBrowserProjectTree(
            groups: workspace.projectGroups, assigned: inSpace.compactMap(\.projectPath),
            current: workspace.browserCurrentProjectPath, populated: Set(rest.compactMap(\.projectPath)),
            showAll: showAll, searching: searching, tag: { profiles.tag(forProject: $0) })
        let shown = pinned.map(\.id) + (byProject
            ? projectRows(tree, groups: groups, searching: searching)
            : list.visibleIDs(collapsed: searching ? [] : collapsedGroups))
        let ctx = Rows(tree: tree, visible: shown, order: shown + registry.entries.map(\.id))
        VStack(spacing: 8) {
            if !registry.favorites.isEmpty { favoritesGrid }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search tabs", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear search")
                }
            }
            .padding(6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            HStack {
                Picker("Group tabs", selection: $byProject) {
                    Text("Tabs").tag(false)
                    Text("Projects").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                if byProject {
                    Toggle(isOn: $showAll) {
                        Label("Show all projects", systemImage: "folder.badge.plus")
                    }
                    .toggleStyle(.button).labelStyle(.iconOnly).controlSize(.small)
                    .help(showAll ? "Hide empty projects" : "Show all projects")
                }
                Button { workspace.newContextualBrowserTab() } label: {
                    Image(systemName: "plus").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("New tab")
            }
            if !selection.isEmpty { selectionBar(ctx) }
            ScrollViewReader { proxy in
                ScrollView {
                    // Nested tab IDs must be mounted for scrollTo even in offscreen folders.
                    VStack(alignment: .leading, spacing: 2) {
                        if !pinnedItems.isEmpty {
                            heading("Pinned", icon: "pin.fill", count: pinnedItems.count)
                                .help("Drop tabs or links here to pin them")
                                .modifier(TabDrop(key: "pinned:", dropTarget: $dropTarget, registry: registry) { ids in
                                    registry.setPinned(ids, true)
                                } openLink: { url in
                                    registry.openLink(url, pinned: true)
                                })
                            ForEach(pinnedItems) { item in
                                switch item {
                                case .live(let entry): row(entry, ctx, reorderable: !byProject)
                                case .dormant(let tab): dormantRow(tab)
                                }
                            }
                        }
                        if searching && matches.isEmpty && closedPins.isEmpty {
                            Text("No matching tabs").foregroundStyle(.secondary).padding(8)
                        } else if byProject {
                            folders(groups: groups, ctx, searching: searching)
                        } else {
                            tabList(list, ctx, searching: searching)
                        }
                    }
                }
                .onChange(of: selectionState, initial: true) { old, new in
                    // Passive project following may have no tab to select yet.
                    if byProject,
                       let current = new.folderToFollow(from: old, current: workspace.browserCurrentProjectPath) {
                        query = ""
                        disclosure.reveal(current, in: tree)
                        DispatchQueue.main.async { proxy.scrollTo(current) }
                    } else if let id = new.id {
                        if !matches.contains(where: { $0.id == id }) { query = "" }
                        if !new.pinned {
                            disclosure.reveal(new.path, in: tree)
                            if let key = selected.flatMap(PCodeBrowserTabList.key(for:)) { collapsedGroups.remove(key) }
                        }
                        DispatchQueue.main.async { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { spaceBar.padding(.top, 6) }
        .padding(9)
        .background(registry.activeSpace.tint.opacity(0.05))
        .background(.bar)
        .background(PCodeBrowserSpaceSwipe { step in
            if let next = registry.adjacentSpace(step) { workspace.switchBrowserSpace(next.id) }
        })
        .onExitCommand { selection.clear() }
        .onChange(of: registry.entries.map(\.id)) { _, ids in selection.prune(keeping: Set(ids)) }
        // Opening a tab from another space (search, the switcher) brings its space along.
        // Only a newly opened tab: moving the current tab to another space leaves you here.
        .onChange(of: selected?.id) { _, _ in
            guard let selected, selected.sessionID == nil, selected.favoriteID == nil,
                  let owner = selected.spaceID, owner != registry.activeSpaceID else { return }
            registry.selectSpace(owner)
        }
    }

    private var favoritesGrid: some View {
        PCodeBrowserFavoritesGrid(workspace: workspace, registry: registry, selectedID: selectedID,
                                  dropTarget: $dropTarget)
    }

    private var spaceBar: some View {
        PCodeBrowserSpaceBar(workspace: workspace, registry: registry, dropTarget: $dropTarget)
    }

    /// Mirrors `folders` so a Shift range in Projects skips collapsed projects.
    private func projectRows(_ tree: PCodeBrowserProjectTree, groups: [String?: [PCodeBrowserEntry]],
                             searching: Bool) -> [UUID] {
        let inactiveCount = tree.inactive.reduce(0) { $0 + $1.paths.count }
        let hideInactive = !searching && disclosure.inactiveCollapsed && PCodeInactiveFolders.isCollapsible(
            activeCount: tree.active.count, inactiveCount: inactiveCount)
        let paths: [String?] = (tree.active + (hideInactive ? [] : tree.inactive.flatMap(\.paths))).map { $0 } + [nil]
        return paths.filter { searching || !disclosure.collapsed.contains($0) }
            .flatMap { (groups[$0] ?? []).map(\.id) }
    }

    private func selectionBar(_ ctx: Rows) -> some View {
        let ids = selection.ordered(in: ctx.order)
        return HStack(spacing: 8) {
            Text(ids.count == 1 ? "1 tab selected" : "\(ids.count) tabs selected")
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
            Spacer(minLength: 0)
            Button { workspace.askBrowserAgent(tabIDs: ids) } label: {
                Label("Ask Agent", systemImage: "sparkles").font(.system(size: 11, weight: .medium))
            }
            .help("Ask the agent about the selected tabs")
            Menu { organizeItems(ids, tree: ctx.tree) } label: { Image(systemName: "folder.badge.gearshape") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Organize selected tabs")
            Button { close(ids) } label: { Image(systemName: "xmark.bin") }.help("Close selected tabs")
            Button { selection.clear() } label: { Image(systemName: "xmark.circle.fill") }
                .foregroundStyle(.secondary).help("Clear selection (Esc)")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    private func addButton(_ path: String?) -> some View {
        Button { workspace.newBrowserTab(projectPath: path) } label: {
            Image(systemName: "plus").frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(path.map { "New tab in \($0)" } ?? "New unsorted tab")
    }

    private func heading(_ name: String, icon: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text("\(count)").monospacedDigit().foregroundStyle(.tertiary)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .frame(height: 26)
    }

    @ViewBuilder
    private func folders(groups: [String?: [PCodeBrowserEntry]], _ ctx: Rows, searching: Bool) -> some View {
        let tree = ctx.tree
        ForEach(tree.active, id: \.self) { path in
            project(path, entries: groups[path] ?? [], ctx, searching: searching)
        }
        let count = tree.inactive.reduce(0) { $0 + $1.paths.count }
        let collapsible = !searching && PCodeInactiveFolders.isCollapsible(
            activeCount: tree.active.count, inactiveCount: count)
        if collapsible {
            Button { disclosure.inactiveCollapsed.toggle() } label: {
                heading("Inactive", icon: disclosure.inactiveCollapsed ? "chevron.right" : "chevron.down", count: count)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        if !collapsible || !disclosure.inactiveCollapsed {
            ForEach(tree.inactive, id: \.tag) { group in
                if let tag = group.tag {
                    Text(tag).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.tertiary)
                        .lineLimit(1).padding(.leading, 10).padding(.top, 5)
                }
                ForEach(group.paths, id: \.self) { path in
                    project(path, entries: groups[path] ?? [], ctx, searching: searching)
                }
            }
        }
        if !searching || groups[nil] != nil {
            project(nil, entries: groups[nil] ?? [], ctx, searching: searching)
        }
    }

    @ViewBuilder
    private func tabList(_ list: PCodeBrowserTabList, _ ctx: Rows, searching: Bool) -> some View {
        if !searching || !list.loose.isEmpty {
            heading("Tabs", icon: "square.on.square", count: list.loose.count)
                .help("Drop tabs here to take them out of their folder, or a link to open it")
                .modifier(TabDrop(key: "tabs:", dropTarget: $dropTarget, registry: registry) { ids in
                    registry.move(ids, toFolder: nil)
                    registry.setPinned(ids, false)
                } openLink: { url in
                    registry.openLink(url)
                })
            rows(list.loose, ctx, reorderable: true)
        }
        ForEach(list.folders, id: \.key) { folder in
            group(folder, icon: "folder", ctx, searching: searching, reorderable: true)
                .modifier(TabDrop(key: folder.key, dropTarget: $dropTarget, registry: registry) { ids in
                    registry.move(ids, toFolder: folder.name)
                    registry.setPinned(ids, false)
                } openLink: { url in
                    registry.openLink(url, folder: folder.name)
                })
                .contextMenu {
                    groupItems(folder)
                    Divider()
                    Button("Rename Folder…") {
                        if let name = Self.askFolderName(title: "Rename Folder", initial: folder.name) {
                            if collapsedGroups.remove(folder.key) != nil {
                                collapsedGroups.insert(PCodeBrowserTabList.folderKey(name))
                            }
                            registry.renameFolder(folder.name, to: name)
                        }
                    }
                    Button("Ungroup Tabs") {
                        collapsedGroups.remove(folder.key)
                        registry.renameFolder(folder.name, to: nil)
                    }
                    Divider()
                    collapseItems(list)
                }
        }
        ForEach(list.sessions, id: \.key) { session in
            group(session, icon: "link", ctx, searching: searching, reorderable: false)
                .contextMenu {
                    groupItems(session)
                    Divider()
                    collapseItems(list)
                }
        }
    }

    @ViewBuilder
    private func groupItems(_ group: PCodeBrowserTabList.Group) -> some View {
        let ids = group.entries.map(\.id)
        Button("Ask Agent About \(ids.count == 1 ? "Tab" : "\(ids.count) Tabs")") {
            workspace.askBrowserAgent(tabIDs: ids)
        }
        Button("Select Tabs") { selection.select(ids) }
    }

    @ViewBuilder
    private func collapseItems(_ list: PCodeBrowserTabList) -> some View {
        Button("Collapse All Groups") { collapsedGroups.formUnion(list.groupKeys) }
        Button("Expand All Groups") { collapsedGroups.subtract(list.groupKeys) }
    }

    private func group(_ group: PCodeBrowserTabList.Group, icon: String, _ ctx: Rows, searching: Bool,
                       reorderable: Bool) -> some View {
        let collapsed = !searching && collapsedGroups.contains(group.key)
        return VStack(spacing: 2) {
            Button { collapsedGroups.formSymmetricDifference([group.key]) } label: {
                HStack(spacing: 0) {
                    if !searching {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 12)
                    }
                    heading(group.name, icon: icon, count: group.entries.count)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(searching)
            if !collapsed { rows(group.entries, ctx, reorderable: reorderable).padding(.leading, 12) }
        }
        .id(group.key)
    }

    private static func askFolderName(title: String, initial: String = "") -> String? {
        askText(title: title, initial: initial, placeholder: "Folder name").flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Returns nil on Cancel, and "" when the user cleared the field.
    static func askText(title: String, initial: String = "", placeholder: String, message: String? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        if let message { alert.informativeText = message }
        let field = NSTextField(string: initial)
        field.placeholderString = placeholder
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func project(_ path: String?, entries: [PCodeBrowserEntry], _ ctx: Rows, searching: Bool) -> some View {
        let target = path ?? ""
        let collapsed = !searching && disclosure.collapsed.contains(path)
        return VStack(spacing: 2) {
            HStack(spacing: 2) {
                Button { disclosure.collapsed.formSymmetricDifference([path]) } label: {
                    HStack(spacing: 0) {
                        if !searching {
                            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 12)
                        }
                        heading(ctx.tree.name(path), icon: path == nil ? "tray" : "folder", count: entries.count)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(searching)
                .help(path ?? "Tabs without a project")
                addButton(path)
            }
            if !collapsed { rows(entries, ctx, reorderable: false).padding(.leading, 12) }
        }
            .id(target)
            .modifier(TabDrop(key: target, dropTarget: $dropTarget, registry: registry) { ids in
                assign(ids, projectPath: path)
            })
    }

    private func rows(_ entries: [PCodeBrowserEntry], _ ctx: Rows, reorderable: Bool) -> some View {
        ForEach(entries, id: \.id) { entry in row(entry, ctx, reorderable: reorderable) }
    }

    private func row(_ entry: PCodeBrowserEntry, _ ctx: Rows, reorderable: Bool) -> some View {
        PCodeBrowserListRow(entry: entry, selected: selectedID == entry.id,
                            marked: selection.ids.contains(entry.id),
                            showProject: !byProject || entry.pinned, projectLabel: ctx.tree.name(entry.projectPath),
                            open: { click(entry.id, ctx) },
                            pin: { registry.togglePin(entry.id) },
                            close: { entry.store.closeTab(entry.id) },
                            rename: { registry.rename(entry.id, to: $0) })
            .id(entry.id)
            .draggable(PCodeBrowserTabDrag.payload(selection.targets(for: entry.id, in: ctx.order)))
            .modifier(RowDrop(enabled: reorderable, registry: registry) { ids in drop(ids, before: entry) })
            .contextMenu {
                let ids = selection.targets(for: entry.id, in: ctx.order)
                if ids.count > 1 {
                    Button("Ask Agent About \(ids.count) Tabs") { workspace.askBrowserAgent(tabIDs: ids) }
                    Divider()
                    organizeItems(ids, tree: ctx.tree)
                    Divider()
                    Button("Copy \(ids.count) URLs") { copyURLs(ids) }
                    Button("Archive \(ids.count) Tabs") {
                        registry.archive(ids)
                        selection.clear()
                    }
                    Button("Close \(ids.count) Tabs") { close(ids) }
                } else {
                    Button("Open in Browser") { workspace.showBrowserTab(entry.id) }
                    if let pane = workspace.selectedPane {
                        Button("Open Beside Session") { workspace.showBrowserTab(entry.id, beside: pane) }
                    }
                    Button("Ask Agent About Tab") { workspace.askBrowserAgent(tabIDs: [entry.id]) }
                    Divider()
                    Button("Rename Tab…") { askRename(entry.id, current: entry.title) }
                    if entry.customTitle != nil {
                        Button("Use Page Title") { registry.rename(entry.id, to: nil) }
                    }
                    Button("Add to Favourites") { registry.addFavorite(from: entry.id) }
                        .disabled(PCodeBrowserRegistry.safeURL(entry.url) == nil)
                    organizeItems([entry.id], tree: ctx.tree)
                    Divider()
                    Button("Copy URL") { copyURLs([entry.id]) }.disabled(entry.url.isEmpty)
                    if entry.sessionID == nil && !entry.pinned {
                        Button("Archive Tab") { registry.archive([entry.id]) }
                    }
                    Button(entry.pinned ? "Close Tab (Stays Pinned)" : "Close Tab") { entry.store.closeTab(entry.id) }
                }
            }
    }

    private func askRename(_ id: UUID, current: String) {
        guard let name = Self.askText(title: "Rename Tab", initial: current, placeholder: "Page title",
                                      message: "Leave it empty to use the page's own title.") else { return }
        registry.rename(id, to: name)
    }

    /// A pinned tab whose page is closed: one click reopens it in place.
    private func dormantRow(_ tab: PCodeBrowserDormantTab) -> some View {
        PCodeBrowserDormantRow(
            tab: tab, profile: workspace.globalBrowserStore.settings.profile(id: tab.profileID),
            open: { workspace.reopenPinnedBrowserTab(tab.id) },
            unpin: { registry.forgetDormant([tab.id]) })
            .id(tab.id)
            .contextMenu {
                Button("Open") { workspace.reopenPinnedBrowserTab(tab.id) }
                Button("Rename Tab…") {
                    guard let name = Self.askText(title: "Rename Tab", initial: tab.title, placeholder: "Page title",
                                                  message: "Leave it empty to use the page's own title.") else { return }
                    registry.rename(tab.id, to: name)
                }
                spaceMenu([tab.id])
                Divider()
                Button("Copy URL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tab.url, forType: .string)
                }
                Button("Unpin Tab") { registry.forgetDormant([tab.id]) }
            }
    }

    @ViewBuilder
    private func spaceMenu(_ ids: [UUID]) -> some View {
        let others = registry.spaces.filter { $0.id != registry.activeSpaceID }
        if !others.isEmpty {
            Menu("Move to Space") {
                ForEach(others) { space in
                    Button(space.name) { registry.move(ids, toSpace: space.id) }
                }
            }
        }
    }

    /// Pin, folder and project actions shared by the row menu and the selection bar.
    @ViewBuilder
    private func organizeItems(_ ids: [UUID], tree: PCodeBrowserProjectTree) -> some View {
        let members = registry.entries.filter { ids.contains($0.id) }
        let noun = ids.count == 1 ? "Tab" : "\(ids.count) Tabs"
        let allPinned = !members.isEmpty && members.allSatisfy(\.pinned)
        Button(allPinned ? "Unpin \(noun)" : "Pin \(noun)") { registry.setPinned(ids, !allPinned) }
        let folders = Set(registry.entries.compactMap(\.folder))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        Menu("Move to Folder") {
            Button("New Folder…") {
                let title = ids.count == 1 ? "New Folder" : "New Folder with \(ids.count) Tabs"
                if let name = Self.askFolderName(title: title) {
                    registry.move(ids, toFolder: name)
                    selection.clear()
                }
            }
            if !folders.isEmpty { Divider() }
            ForEach(folders, id: \.self) { folder in
                Button(folder) { registry.move(ids, toFolder: folder) }
                    .disabled(members.allSatisfy { $0.folder == folder })
            }
            if members.contains(where: { $0.folder != nil }) {
                Divider()
                Button("Remove from Folder") { registry.move(ids, toFolder: nil) }
            }
        }
        Menu("Move to Project") {
            ForEach(tree.targets, id: \.self) { path in
                Button(tree.name(path)) { assign(ids, projectPath: path) }
                    .disabled(members.allSatisfy { $0.projectPath == path })
            }
            Button("Unsorted") { assign(ids, projectPath: nil) }
                .disabled(members.allSatisfy { $0.projectPath == nil })
        }
        spaceMenu(ids)
        if ids.count > 1 {
            Button("Group by Site") { registry.groupBySite(ids) }
                .help("File tabs that share a site into a folder named after it")
        }
    }

    private func click(_ id: UUID, _ ctx: Rows) {
        let kind = PCodeBrowserTabSelection.Click(NSApp.currentEvent?.modifierFlags ?? [])
        if selection.click(id, kind, current: selectedID, in: ctx.visible) { workspace.showBrowserTab(id) }
    }

    /// Dropping onto a row files the tabs beside it: same folder, same pin state, just above it.
    private func drop(_ ids: [UUID], before target: PCodeBrowserEntry) {
        let moving = ids.filter { $0 != target.id }
        guard !moving.isEmpty else { return }
        registry.move(moving, toFolder: target.folder)
        registry.setPinned(moving, target.pinned)
        registry.reorder(moving, before: target.id)
    }

    /// Each tab may offer its project's profile, so this goes through the workspace.
    private func assign(_ ids: [UUID], projectPath: String?) {
        for id in ids { workspace.assignBrowserTab(id, projectPath: projectPath) }
    }

    private func copyURLs(_ ids: [UUID]) {
        let wanted = Set(ids)
        let urls = registry.entries.filter { wanted.contains($0.id) && !$0.url.isEmpty }.map(\.url)
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.joined(separator: "\n"), forType: .string)
    }

    private func close(_ ids: [UUID]) {
        let wanted = Set(ids)
        for entry in registry.entries where wanted.contains(entry.id) { entry.store.closeTab(entry.id) }
        selection.clear()
    }
}

/// Accepts dragged sidebar tabs, and links dragged out of a page when `openLink` is set,
/// and highlights while they hover.
struct TabDrop: ViewModifier {
    let key: String
    @Binding var dropTarget: String?
    let registry: PCodeBrowserRegistry
    let perform: ([UUID]) -> Void
    var openLink: ((URL) -> Void)? = nil

    func body(content: Content) -> some View {
        content
            .background(Color.accentColor.opacity(dropTarget == key ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .onDrop(of: openLink == nil ? [.plainText] : [.url, .plainText], isTargeted: Binding(
                get: { dropTarget == key },
                set: { active in if active { dropTarget = key } else if dropTarget == key { dropTarget = nil } }
            )) { providers in
                PCodeBrowserTabDrag.load(providers, links: openLink != nil) { items, links in
                    let ids = PCodeBrowserTabDrag.ids(from: items, among: Set(registry.entries.map(\.id)))
                    if !ids.isEmpty {
                        perform(ids)
                    } else if let openLink {
                        links.forEach(openLink)
                    }
                }
                return true
            }
    }
}

/// Lets a row take a drop to insert above it, showing an insertion line while targeted.
private struct RowDrop: ViewModifier {
    let enabled: Bool
    let registry: PCodeBrowserRegistry
    let perform: ([UUID]) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .overlay(alignment: .top) {
                    if targeted {
                        Capsule().fill(Color.accentColor).frame(height: 2).offset(y: -2).allowsHitTesting(false)
                    }
                }
                .dropDestination(for: String.self) { items, _ in
                    let ids = PCodeBrowserTabDrag.ids(from: items, among: Set(registry.entries.map(\.id)))
                    guard !ids.isEmpty else { return false }
                    perform(ids)
                    return true
                } isTargeted: { targeted = $0 }
        } else {
            content
        }
    }
}

@MainActor
private struct PCodeBrowserListRow: View {
    let entry: PCodeBrowserEntry
    let selected: Bool
    /// Part of a multi-selection, as opposed to the tab on screen.
    var marked = false
    let showProject: Bool
    var projectLabel: String? = nil
    let open: () -> Void
    var pin: (() -> Void)?
    var close: (() -> Void)?
    /// Double-clicking the title edits it in place; an empty name goes back to the page's.
    var rename: ((String?) -> Void)?
    @State private var hovered = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Button(action: open) {
                HStack(spacing: 7) {
                    PCodeBrowserProfileBadge(profile: entry.store.profile(for: entry.tab))
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        Text(detail).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if entry.sessionID != nil {
                        Image(systemName: "link").foregroundStyle(Color.accentColor)
                            .help(entry.sessionName ?? "Connected to session")
                    }
                }
                .contentShape(Rectangle())
            }
            .help([entry.title, entry.url, entry.profileName, entry.sessionName].compactMap { $0 }.joined(separator: "\n"))
            if let pin, hovered || entry.pinned {
                Button(action: pin) { Image(systemName: entry.pinned ? "pin.fill" : "pin") }
                    .help(entry.pinned ? "Unpin tab" : "Pin tab")
            } else if entry.pinned {
                Image(systemName: "pin.fill").foregroundStyle(.secondary)
            }
            if hovered, let close {
                Button(action: close) { Image(systemName: "xmark").frame(width: 14, height: 14) }
                    .help(entry.pinned ? "Close tab (it stays pinned)" : "Close tab")
            }
        }
        .font(.system(size: 10, weight: .medium))
        .buttonStyle(.plain)
        .padding(6)
        .background(background, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(marked ? 0.55 : 0)))
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private var title: some View {
        if editing, let rename {
            TextField("Page title", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($fieldFocused)
                .onSubmit {
                    editing = false
                    rename(draft)
                }
                .onExitCommand { editing = false }
                .onChange(of: fieldFocused) { _, focused in if !focused { editing = false } }
                .onAppear { fieldFocused = true }
        } else {
            Text(entry.title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    guard rename != nil else { return }
                    draft = entry.customTitle ?? entry.title
                    editing = true
                })
        }
    }

    private var background: Color {
        if selected { return Color.accentColor.opacity(0.18) }
        if marked { return Color.accentColor.opacity(0.1) }
        return Color.primary.opacity(hovered ? 0.06 : 0)
    }

    private var detail: String {
        let host = URL(string: entry.url)?.host
        // An unassigned tab has nothing worth naming here.
        let project = entry.projectPath.map { projectLabel ?? browserProjectName($0) }
        return [host, showProject ? project : nil, entry.profileName]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

@MainActor
struct PCodeBrowserSwitcher: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let pane: PCodeSessionPane?
    var newTabProject: String? = nil
    let dismiss: () -> Void
    @State private var query = ""
    @State private var selection: UUID?

    private var results: [PCodeBrowserEntry] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = registry.entries.filter { search.isEmpty || $0.matches(search) }
        guard let pane else { return matches }
        let order = PCodeBrowserTabOrder(sessionID: pane.id, projectPath: pane.projectPath)
        return matches.sorted {
            order.priority(sessionID: $0.sessionID, projectPath: $0.projectPath)
                < order.priority(sessionID: $1.sessionID, projectPath: $1.projectPath)
        }
    }

    var body: some View {
        let entries = results
        let ids = entries.map(\.id)
        let index = selection.flatMap { ids.firstIndex(of: $0) } ?? 0
        let selected = ids.isEmpty ? nil : ids[index]
        let target = pane ?? workspace.selectedPane
        VStack(spacing: 10) {
            PCodeBrowserSearchField(query: $query, move: { delta in
                guard !ids.isEmpty else { return }
                selection = ids[(index + delta + ids.count) % ids.count]
            }, submit: { flags in
                if flags.contains(.command) {
                    newTab()
                } else if let selected {
                    open(selected, beside: flags.contains(.option) ? target : pane)
                }
            }, cancel: dismiss)
            .onChange(of: query) { _, _ in selection = nil }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(entries, id: \.id) { entry in
                            PCodeBrowserListRow(entry: entry, selected: entry.id == selected, showProject: true,
                                                open: { open(entry.id, beside: pane) })
                                .id(entry.id)
                        }
                    }
                }
                .overlay {
                    if entries.isEmpty {
                        Text(query.isEmpty ? "No open tabs" : "No matching tabs").foregroundStyle(.secondary)
                    }
                }
                .onChange(of: selected) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .frame(height: 290)
            Divider()
            HStack {
                Button("New Tab  ⌘↩", action: newTab).keyboardShortcut(.return, modifiers: .command)
                Spacer()
                if let target {
                    Button(pane == nil ? "Beside Session  ⌥↩" : "Beside Session  ↩") {
                        if let selected { open(selected, beside: target) }
                    }
                    .keyboardShortcut(.return, modifiers: .option)
                    .disabled(selected == nil)
                }
                Button(pane == nil ? "Browser  ↩" : "Browser") {
                    if let selected { open(selected, beside: nil) }
                }
                .disabled(selected == nil)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func open(_ id: UUID, beside target: PCodeSessionPane?) {
        dismiss()
        workspace.showBrowserTab(id, beside: target)
    }

    private func newTab() {
        dismiss()
        if let newTabProject {
            workspace.newBrowserTab(projectPath: newTabProject)
        } else {
            workspace.newContextualBrowserTab(beside: pane)
        }
    }
}

/// The field editor normally consumes arrows and Option-Return before SwiftUI sees them.
private struct PCodeBrowserSearchField: NSViewRepresentable {
    @Binding var query: String
    let move: (Int) -> Void
    let submit: (NSEvent.ModifierFlags) -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search tabs, URLs, profiles and sessions"
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        DispatchQueue.main.async { [weak field] in
            guard let field else { return }
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: PCodeBrowserSearchField

        init(_ parent: PCodeBrowserSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.submit(NSApp.currentEvent?.modifierFlags ?? [])
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
