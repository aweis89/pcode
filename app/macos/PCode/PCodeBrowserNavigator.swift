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

@MainActor
struct PCodeBrowserNavigator: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let selectedID: UUID?
    @State private var query = ""
    @State private var recent = false
    @State private var dropTarget: String?

    private var projects: [String] {
        PCodeBrowserTabOrder.projects(workspace.browserProjectPaths, including: registry.entries.compactMap(\.projectPath))
    }

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = registry.entries.filter { search.isEmpty || $0.matches(search) }
        let pinned = matches.filter(\.pinned)
        let rest = matches.filter { !$0.pinned }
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
                addButton(nil)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !pinned.isEmpty {
                            heading("Pinned", icon: "pin.fill", count: pinned.count)
                            rows(pinned)
                        }
                        if !search.isEmpty && matches.isEmpty {
                            Text("No matching tabs").foregroundStyle(.secondary).padding(8)
                        } else if recent {
                            if !rest.isEmpty {
                                heading("Recent", icon: "clock", count: rest.count)
                                rows(rest)
                            }
                        } else {
                            let groups = Dictionary(grouping: rest, by: \.projectPath)
                            ForEach(projects, id: \.self) { path in
                                project(path, entries: groups[path] ?? [], searching: !search.isEmpty)
                            }
                            project(nil, entries: groups[nil] ?? [], searching: !search.isEmpty)
                        }
                    }
                }
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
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
        .help(path.map { "New tab in \($0)" } ?? "New tab")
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
    private func project(_ path: String?, entries: [PCodeBrowserEntry], searching: Bool) -> some View {
        if !searching || !entries.isEmpty {
            let target = path ?? ""
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    heading(browserProjectName(path), icon: path == nil ? "tray" : "folder", count: entries.count)
                        .help(path ?? "Tabs without a project")
                    addButton(path)
                }
                rows(entries)
            }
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
    }

    private func rows(_ entries: [PCodeBrowserEntry]) -> some View {
        ForEach(entries, id: \.id) { entry in
            PCodeBrowserListRow(entry: entry, selected: selectedID == entry.id,
                                showProject: recent || entry.pinned,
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
                        ForEach(projects, id: \.self) { path in
                            Button(browserProjectName(path)) { workspace.assignBrowserTab(entry.id, projectPath: path) }
                                .disabled(path == entry.projectPath)
                        }
                        Button("Other") { workspace.assignBrowserTab(entry.id, projectPath: nil) }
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
        return [host, showProject ? browserProjectName(entry.projectPath) : nil, entry.profileName]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

@MainActor
struct PCodeBrowserSwitcher: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let pane: PCodeSessionPane?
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
        if let pane {
            workspace.newSideTab(pane, profileID: nil)
        } else {
            workspace.newBrowserTab(projectPath: nil)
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
