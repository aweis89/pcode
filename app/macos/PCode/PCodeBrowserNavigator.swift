import AppKit
import SwiftUI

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

    @ObservedObject private var profiles = PCodeProfileStore.shared
    @State private var disclosure = PCodeBrowserProjectTree.Disclosure()
    @State private var collapsedGroups: Set<String> = []
    @AppStorage("browser.showAllProjects") private var showAll = false
    @AppStorage("browser.groupByProject") private var byProject = false

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = registry.entries.filter { search.isEmpty || $0.matches(search) }
        // Projects keeps recency for pins; the Tabs view never moves a tab because you used it.
        let pins = matches.filter(\.pinned)
        let pinned = byProject ? pins : pins.sorted { $0.order > $1.order }
        let rest = matches.filter { !$0.pinned }
        let groups = Dictionary(grouping: rest, by: \.projectPath)
        let selected = registry.entries.first { $0.id == selectedID }
        let selection = PCodeBrowserProjectTree.Selection(
            id: selected?.id, path: selected?.projectPath, pinned: selected?.pinned ?? false,
            revealID: workspace.browserRevealID)
        let tree = PCodeBrowserProjectTree(
            groups: workspace.projectGroups, assigned: registry.entries.compactMap(\.projectPath),
            current: workspace.browserCurrentProjectPath, populated: Set(rest.compactMap(\.projectPath)),
            showAll: showAll, searching: !search.isEmpty, tag: { profiles.tag(forProject: $0) })
        VStack(spacing: 8) {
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
            ScrollViewReader { proxy in
                ScrollView {
                    // Nested tab IDs must be mounted for scrollTo even in offscreen folders.
                    VStack(alignment: .leading, spacing: 2) {
                        if !pinned.isEmpty {
                            heading("Pinned", icon: "pin.fill", count: pinned.count)
                            rows(pinned, tree: tree)
                        }
                        if !search.isEmpty && matches.isEmpty {
                            Text("No matching tabs").foregroundStyle(.secondary).padding(8)
                        } else if byProject {
                            folders(tree, groups: groups, searching: !search.isEmpty)
                        } else {
                            tabList(PCodeBrowserTabList(rest), tree: tree, searching: !search.isEmpty)
                        }
                    }
                }
                .onChange(of: selection, initial: true) { old, new in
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
        .padding(9)
        .background(.bar)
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
    private func folders(_ tree: PCodeBrowserProjectTree, groups: [String?: [PCodeBrowserEntry]],
                         searching: Bool) -> some View {
        ForEach(tree.active, id: \.self) { path in
            project(path, entries: groups[path] ?? [], tree: tree, searching: searching)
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
                    project(path, entries: groups[path] ?? [], tree: tree, searching: searching)
                }
            }
        }
        if !searching || groups[nil] != nil {
            project(nil, entries: groups[nil] ?? [], tree: tree, searching: searching)
        }
    }

    @ViewBuilder
    private func tabList(_ list: PCodeBrowserTabList, tree: PCodeBrowserProjectTree, searching: Bool) -> some View {
        if !searching || !list.loose.isEmpty {
            heading("Tabs", icon: "square.on.square", count: list.loose.count)
                .help("Drop a tab here to take it out of its folder")
                .modifier(TabDrop(key: "tabs:", dropTarget: $dropTarget, registry: registry) { id in
                registry.move(id, toFolder: nil)
            })
            rows(list.loose, tree: tree)
        }
        ForEach(list.folders, id: \.key) { folder in
            group(folder, icon: "folder", tree: tree, searching: searching)
                .modifier(TabDrop(key: folder.key, dropTarget: $dropTarget, registry: registry) { id in
                    registry.move(id, toFolder: folder.name)
                })
                .contextMenu {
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
                }
        }
        ForEach(list.sessions, id: \.key) { session in
            group(session, icon: "link", tree: tree, searching: searching)
        }
    }

    private func group(_ group: PCodeBrowserTabList.Group, icon: String, tree: PCodeBrowserProjectTree,
                       searching: Bool) -> some View {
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
            if !collapsed { rows(group.entries, tree: tree).padding(.leading, 12) }
        }
        .id(group.key)
    }

    private static func askFolderName(title: String, initial: String = "") -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: initial)
        field.placeholderString = "Folder name"
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func project(_ path: String?, entries: [PCodeBrowserEntry], tree: PCodeBrowserProjectTree,
                         searching: Bool) -> some View {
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
                        heading(tree.name(path), icon: path == nil ? "tray" : "folder", count: entries.count)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(searching)
                .help(path ?? "Tabs without a project")
                addButton(path)
            }
            if !collapsed { rows(entries, tree: tree).padding(.leading, 12) }
        }
            .id(target)
            .modifier(TabDrop(key: target, dropTarget: $dropTarget, registry: registry) { id in
                workspace.assignBrowserTab(id, projectPath: path)
            })
    }

    private func rows(_ entries: [PCodeBrowserEntry], tree: PCodeBrowserProjectTree) -> some View {
        ForEach(entries, id: \.id) { entry in
            PCodeBrowserListRow(entry: entry, selected: selectedID == entry.id,
                                showProject: !byProject || entry.pinned, projectLabel: tree.name(entry.projectPath),
                                open: { workspace.showBrowserTab(entry.id) },
                                pin: { registry.togglePin(entry.id) },
                                close: { entry.store.closeTab(entry.id) })
                .id(entry.id)
                .draggable("pcode-tab:\(entry.id.uuidString)")
                .contextMenu {
                    Button("Open in Browser") { workspace.showBrowserTab(entry.id) }
                    if let pane = workspace.selectedPane {
                        Button("Open Beside Session") { workspace.showBrowserTab(entry.id, beside: pane) }
                    }
                    Button(entry.pinned ? "Unpin Tab" : "Pin Tab") { registry.togglePin(entry.id) }
                    let folders = Set(registry.entries.compactMap(\.folder))
                        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    Menu("Move to Folder") {
                        Button("New Folder…") {
                            if let name = Self.askFolderName(title: "New Folder") { registry.move(entry.id, toFolder: name) }
                        }
                        if !folders.isEmpty { Divider() }
                        ForEach(folders, id: \.self) { folder in
                            Button(folder) { registry.move(entry.id, toFolder: folder) }
                                .disabled(folder == entry.folder)
                        }
                        if entry.folder != nil {
                            Divider()
                            Button("Remove from Folder") { registry.move(entry.id, toFolder: nil) }
                        }
                    }
                    Menu("Move to Project") {
                        ForEach(tree.targets, id: \.self) { path in
                            Button(tree.name(path)) { workspace.assignBrowserTab(entry.id, projectPath: path) }
                                .disabled(path == entry.projectPath)
                        }
                        Button("Unsorted") { workspace.assignBrowserTab(entry.id, projectPath: nil) }
                            .disabled(entry.projectPath == nil)
                    }
                    Divider()
                    Button("Copy URL") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.url, forType: .string)
                    }.disabled(entry.url.isEmpty)
                    Button("Close Tab") { entry.store.closeTab(entry.id) }
                }
        }
    }
}

/// Accepts a dragged sidebar tab and highlights while one hovers.
private struct TabDrop: ViewModifier {
    let key: String
    @Binding var dropTarget: String?
    let registry: PCodeBrowserRegistry
    let perform: (UUID) -> Void

    func body(content: Content) -> some View {
        content
            .background(Color.accentColor.opacity(dropTarget == key ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { items, _ in
                guard let item = items.first, item.hasPrefix("pcode-tab:"),
                      let id = UUID(uuidString: String(item.dropFirst("pcode-tab:".count))),
                      registry.entries.contains(where: { $0.id == id }) else { return false }
                perform(id)
                return true
            } isTargeted: { active in
                if active { dropTarget = key } else if dropTarget == key { dropTarget = nil }
            }
    }
}

@MainActor
private struct PCodeBrowserListRow: View {
    let entry: PCodeBrowserEntry
    let selected: Bool
    let showProject: Bool
    var projectLabel: String? = nil
    let open: () -> Void
    var pin: (() -> Void)?
    var close: (() -> Void)?
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 5) {
            Button(action: open) {
                HStack(spacing: 7) {
                    PCodeBrowserProfileBadge(profile: entry.store.profile(for: entry.tab))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title).font(.system(size: 12, weight: selected ? .semibold : .regular))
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
                Button(action: close) { Image(systemName: "xmark").frame(width: 14, height: 14) }.help("Close tab")
            }
        }
        .font(.system(size: 10, weight: .medium))
        .buttonStyle(.plain)
        .padding(6)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(hovered ? 0.06 : 0),
                    in: RoundedRectangle(cornerRadius: 6))
        .onHover { hovered = $0 }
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
