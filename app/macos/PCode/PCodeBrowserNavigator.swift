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

@MainActor
struct PCodeBrowserNavigator: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let selectedID: UUID?
    @State private var query = ""
    @State private var recent = false
    @State private var dropTarget: String?

    @ObservedObject private var profiles = PCodeProfileStore.shared
    @State private var disclosure = PCodeBrowserProjectTree.Disclosure()
    @AppStorage("browser.showAllProjects") private var showAll = false

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = registry.entries.filter { search.isEmpty || $0.matches(search) }
        let pinned = matches.filter(\.pinned)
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
                Picker("Group tabs", selection: $recent) {
                    Text("Projects").tag(false)
                    Text("Recent").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                if !recent {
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
                        } else if recent {
                            if !rest.isEmpty {
                                heading("Recent", icon: "clock", count: rest.count)
                                rows(rest, tree: tree)
                            }
                        } else {
                            folders(tree, groups: groups, searching: !search.isEmpty)
                        }
                    }
                }
                .onChange(of: selection, initial: true) { old, new in
                    // Passive project following may have no tab to select yet.
                    if let current = new.folderToFollow(from: old, current: workspace.browserCurrentProjectPath) {
                        recent = false
                        query = ""
                        disclosure.reveal(current, in: tree)
                        DispatchQueue.main.async { proxy.scrollTo(current) }
                    } else if let id = new.id {
                        if !matches.contains(where: { $0.id == id }) { query = "" }
                        if !new.pinned { disclosure.reveal(new.path, in: tree) }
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
            .background(Color.accentColor.opacity(dropTarget == target ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { items, _ in
                guard let item = items.first, item.hasPrefix("pcode-tab:"),
                      let id = UUID(uuidString: String(item.dropFirst("pcode-tab:".count))),
                      registry.entries.contains(where: { $0.id == id }) else { return false }
                workspace.assignBrowserTab(id, projectPath: path)
                return true
            } isTargeted: { active in
                if active { dropTarget = target } else if dropTarget == target { dropTarget = nil }
            }
    }

    private func rows(_ entries: [PCodeBrowserEntry], tree: PCodeBrowserProjectTree) -> some View {
        ForEach(entries, id: \.id) { entry in
            PCodeBrowserListRow(entry: entry, selected: selectedID == entry.id,
                                showProject: recent || entry.pinned, projectLabel: tree.name(entry.projectPath),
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
        return [host, showProject ? (projectLabel ?? browserProjectName(entry.projectPath)) : nil, entry.profileName]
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
