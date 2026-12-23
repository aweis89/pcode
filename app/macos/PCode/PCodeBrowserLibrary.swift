import SwiftUI

/// One selection model across the Library's non-history collections. Never apply a
/// bulk action to rows hidden by the current search or project filter.
@MainActor
struct PCodeBrowserLibraryList: View {
    @ObservedObject var model: PCodeBrowserHistoryModel
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var registry: PCodeBrowserRegistry
    @ObservedObject var source: PCodeInspectorBrowserStore
    @State private var creating = false
    @State private var selection: Set<UUID> = []
    @State private var allProjects = false
    @State private var pendingRemoval: [Row] = []
    @State private var editing: [PCodeBrowserLibraryBookmark] = []

    private struct Row: Identifiable {
        enum Kind: String {
            case bookmark = "bookmark"
            case favorite = "star.fill"
            case pin = "pin.fill"
            case dormant = "pin"
            case archive = "archivebox"
        }
        let id: UUID
        let kind: Kind
        let title: String
        let url: String
        let details: String
    }

    private var project: String? { source.projectPath ?? browser.currentProjectPath }

    private var rows: [Row] {
        let profile = model.profileID
        var result: [Row] = []
        func location(_ folder: String?, _ space: UUID?) -> String {
            [folder, registry.spaces.first { $0.id == space }?.name].compactMap { $0 }.joined(separator: " · ")
        }
        switch model.section {
        case .bookmarks:
            for item in registry.libraryBookmarks where item.profileID == profile {
                guard allProjects || item.projectPath == nil || item.projectPath == project else { continue }
                let scope = item.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Shared"
                let labels = [scope, item.folder].compactMap { $0 } + item.tags.map { "#" + $0 }
                result.append(Row(id: item.id, kind: .bookmark, title: item.title, url: item.url,
                                  details: labels.joined(separator: " · ")))
            }
        case .pins:
            for item in registry.allFavorites where item.profileID == profile {
                result.append(Row(id: item.id, kind: .favorite, title: item.title, url: item.url,
                                  details: location(nil, item.spaceID)))
            }
            for item in registry.entries where item.pinned && item.favoriteID == nil && item.tab.historyProfileID == profile {
                guard let url = PCodeBrowserRegistry.safeURL(item.url) else { continue }
                result.append(Row(id: item.id, kind: .pin, title: item.title, url: url,
                                  details: location(item.folder, item.spaceID)))
            }
            for item in registry.dormant where item.profileID == profile {
                result.append(Row(id: item.id, kind: .dormant, title: item.title, url: item.url,
                                  details: location(item.folder, item.spaceID)))
            }
        case .archive:
            for item in registry.archive where item.profileID == profile {
                result.append(Row(id: item.id, kind: .archive, title: item.displayTitle, url: item.url,
                                  details: location(item.folder, item.spaceID)))
            }
        case .history, .agent: break
        }
        let terms = PCodePickMatch.terms(model.query)
        if terms.isEmpty { return result }
        return result.filter { PCodeBrowserPalette.isStrong(terms: terms, texts: [$0.title, $0.url, $0.details]) }
    }

    var body: some View {
        let visible = rows
        let selected = visible.filter { selection.contains($0.id) }
        VStack(spacing: 0) {
            if model.section == .bookmarks {
                HStack {
                    Picker("Projects", selection: $allProjects) {
                        Text(project.map { URL(fileURLWithPath: $0).lastPathComponent + " + Shared" } ?? "Shared").tag(false)
                        Text("All projects").tag(true)
                    }.labelsHidden().fixedSize()
                    Spacer()
                    Menu("Bookmark Current Page") {
                        if let project { Button("This Project") { saveCurrent(project: project) } }
                        Button("All Projects") { saveCurrent(project: nil) }
                    }.fixedSize().disabled(!canSaveCurrent)
                }.padding(10)
            }
            List(visible, selection: $selection) { row in
                HStack {
                    Image(systemName: row.kind.rawValue).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title.isEmpty ? row.url : row.title).lineLimit(1)
                        Text([row.details, PCodeBrowserHistory.displayURL(row.url)].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button { open(row) } label: { Image(systemName: "arrow.up.forward") }
                        .buttonStyle(.borderless).help("Open")
                }.padding(.vertical, 3).help(row.url).tag(row.id)
            }
            .overlay {
                if visible.isEmpty { Text(model.query.isEmpty ? "No items in this collection" : "No matching items").foregroundStyle(.secondary) }
            }
            .onDeleteCommand { pendingRemoval = selected }
            Divider()
            HStack {
                Text(selected.isEmpty ? "\(visible.count) items" : "\(selected.count) selected").foregroundStyle(.secondary)
                Spacer()
                Button("Open") { selected.forEach(open) }.disabled(selected.isEmpty)
                if model.section == .bookmarks {
                    Button("Edit…") {
                        let ids = Set(selected.map(\.id))
                        creating = false
                        editing = registry.libraryBookmarks.filter { ids.contains($0.id) }
                    }.disabled(selected.isEmpty)
                } else {
                    Button("Copy to Bookmarks") {
                        for row in selected {
                            guard let url = URL(string: row.url) else { continue }
                            registry.saveBookmark(url: url, title: row.title, profileID: model.profileID, projectPath: project)
                        }
                        model.section = .bookmarks
                    }.disabled(selected.isEmpty).help("Save for this project, or share if no project is selected")
                }
                Button("Remove…", role: .destructive) { pendingRemoval = selected }.disabled(selected.isEmpty)
            }.padding(10).controlSize(.small)
        }
        .confirmationDialog("Remove \(pendingRemoval.count) items from \(model.section.rawValue)?",
                            isPresented: Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } }),
                            presenting: pendingRemoval) { items in
            Button("Remove", role: .destructive) { remove(items) }
        } message: { _ in Text("Open tabs will stay open.") }
        .sheet(isPresented: Binding(get: { !editing.isEmpty }, set: { if !$0 { editing = [] } })) {
            if let first = editing.first {
                PCodeBrowserBookmarkEditor(first: first, multiple: editing.count > 1) { title, folder, tags in
                    if creating, let url = URL(string: first.url) {
                        if let saved = registry.saveBookmark(url: url, title: title ?? first.title, profileID: first.profileID,
                                                             projectPath: first.projectPath, folder: folder, tags: tags ?? []) {
                            model.query = ""
                            selection = [saved.id]
                        }
                        return
                    }
                    registry.updateBookmarks(Set(editing.map(\.id))) { item in
                        if let title { item.title = title }
                        if let folder { item.folder = folder }
                        if let tags { item.tags = tags }
                    }
                }
            }
        }
    }

    private var canSaveCurrent: Bool {
        let tab = source.activeTab
        return !tab.isClosed && tab.historyProfileID == model.profileID && PCodeBrowserRegistry.safeURL(tab.currentURLString) != nil
    }

    private func saveCurrent(project: String?) {
        let tab = source.activeTab
        guard canSaveCurrent, let draft = PCodeBrowserLibraryBookmark(
            id: UUID(), url: tab.currentURLString, title: tab.pageTitle, profileID: model.profileID,
            projectPath: project, folder: nil, tags: []).sanitized else { NSSound.beep(); return }
        let existing = registry.libraryBookmarks.first {
            $0.url == draft.url && $0.profileID == draft.profileID && $0.projectPath == project
        }
        creating = existing == nil
        editing = [existing ?? draft]
    }

    private func open(_ row: Row) {
        // The Library can outlive the window it was opened from, whose Browser then has nowhere to show a page.
        let browser = browser.window == nil
            ? PCodeWorkspaceController.navigationWorkspace()?.browser ?? browser : browser
        switch row.kind {
        case .bookmark: browser.openLibraryBookmark(row.id)
        case .archive: browser.restoreArchivedTab(row.id)
        case .favorite: browser.openFavorite(row.id)
        case .pin:
            if let entry = registry.entries.first(where: { $0.id == row.id }) { browser.showRestoredTab(entry.tab) }
        case .dormant: browser.reopenPinnedTab(row.id)
        }
    }

    private func remove(_ items: [Row]) {
        let groups = Dictionary(grouping: items, by: \.kind)
        for (kind, records) in groups {
            let ids = records.map(\.id)
            switch kind {
            case .bookmark: registry.removeBookmarks(Set(ids))
            case .archive: registry.removeArchived(ids)
            case .favorite: ids.forEach(registry.removeFavorite)
            case .pin: registry.setPinned(ids, false)
            case .dormant: registry.forgetDormant(ids)
            }
        }
        selection.removeAll()
    }
}

private struct PCodeBrowserBookmarkEditor: View {
    @Environment(\.dismiss) private var dismiss
    let multiple: Bool
    let save: (String?, String?, [String]?) -> Void
    @State private var title: String
    @State private var folder: String
    @State private var tags: String
    @State private var changeFolder = false
    @State private var changeTags = false

    init(first: PCodeBrowserLibraryBookmark, multiple: Bool, save: @escaping (String?, String?, [String]?) -> Void) {
        self.multiple = multiple
        self.save = save
        _title = State(initialValue: first.title)
        _folder = State(initialValue: multiple ? "" : first.folder ?? "")
        _tags = State(initialValue: multiple ? "" : first.tags.joined(separator: ", "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(multiple ? "Edit Selected Bookmarks" : "Edit Bookmark").font(.headline)
            if !multiple { TextField("Title", text: $title) }
            if multiple { Toggle("Replace folder", isOn: $changeFolder) }
            TextField("Folder", text: $folder).disabled(multiple && !changeFolder)
            if multiple { Toggle("Replace tags", isOn: $changeTags) }
            TextField("Tags, separated by commas", text: $tags).disabled(multiple && !changeTags)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    save(multiple ? nil : title, multiple && !changeFolder ? nil : folder,
                         multiple && !changeTags ? nil : tags.components(separatedBy: ","))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(multiple && !changeTags && !changeFolder)
            }
        }.padding(20).frame(width: 380)
    }
}
