import AppKit
import SwiftUI
import UniformTypeIdentifiers

private func browserProjectName(_ path: String) -> String {
    let normalized = PCodePaths.normalize(path)
    if normalized == PCodePaths.normalize(NSHomeDirectory()) { return "~" }
    let last = (normalized as NSString).lastPathComponent
    return last.isEmpty ? normalized : last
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
}

/// The sidebar tab list: loose tabs, then the user's folders, then tabs connected to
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
extension PCodeWindowBrowser {
    /// Open a tab from its Quick Keys letter. Unlike a click, that has to move the keyboard too.
    func jumpToTab(_ open: () -> Void) {
        open()
        if isFocused { focusPage() }
    }

    func focusPage() {
        // A tab that was in the background isn't in the window until the next display.
        PCodePendingSelection.afterDisplay { [weak self] in
            guard let self, self.isFocused, self.window?.attachedSheet == nil else { return }
            let page = self.displayedStore.activeTab
            if Self.copyableURL(of: page) == nil {
                // A blank tab: the next thing typed is an address.
                page.requestAddressFocus()
            } else {
                // Still loading its view, it takes no keys, but nor does the pane just left.
                let view = page.loadedWebView
                self.window?.makeFirstResponder(view?.window === self.window ? view : nil)
            }
        }
    }
}

@MainActor
struct PCodeBrowserNavigator: View {
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var registry: PCodeBrowserRegistry
    let selectedID: UUID?
    @State private var query = ""
    @State private var searchExpanded = false
    @FocusState private var searchFocused: Bool
    @State private var dropTarget: String?
    @State private var selection = PCodeBrowserTabSelection()
    @State private var collapsedGroups: Set<String> = []

    /// What every row needs to resolve a click, drag or menu against the selection.
    private struct Rows {
        /// Top-to-bottom rows on screen, for Shift ranges.
        let visible: [UUID]
        /// `visible` then every tab, so hidden selected tabs keep a stable position.
        let order: [UUID]
    }

    private struct SelectionTarget: Equatable {
        let id: UUID?
        let pinned: Bool
        let groupKey: String?
    }

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !search.isEmpty
        let space = browser.activeSpaceID
        // Favourites live in their grid; other spaces' tabs stay out of sight.
        let inSpace = registry.entries.filter { $0.favoriteID == nil && $0.belongs(to: browser.activeSpace) }
        let matches = inSpace.filter { search.isEmpty || $0.matches(search) }
        let closedPins = registry.dormant.filter {
            ($0.spaceID ?? space) == space && (search.isEmpty || $0.matches(search))
        }
        // Keep opening order for pins so a tab never moves because you used it.
        let pinned = matches.filter(\.pinned).sorted { $0.order > $1.order }
        let pinnedItems = PCodeBrowserPinnedItem.merge(pinned, closedPins)
        let rest = matches.filter { !$0.pinned }
        let list = PCodeBrowserTabList(rest)
        let selected = registry.entries.first { $0.id == selectedID }
        let selectionTarget = SelectionTarget(
            id: selected?.id, pinned: selected?.pinned ?? false,
            groupKey: selected.flatMap(PCodeBrowserTabList.key(for:)))
        let shown = pinned.map(\.id) + list.visibleIDs(collapsed: searching ? [] : collapsedGroups)
        let ctx = Rows(visible: shown, order: shown + registry.entries.map(\.id))
        VStack(spacing: 8) {
            if !registry.favorites(in: space).isEmpty { favoritesGrid }
            tabsHeader
            if !selection.isEmpty { selectionBar(ctx) }
            ScrollViewReader { proxy in
                ScrollView {
                    // Nested tab IDs must be mounted for scrollTo even in offscreen folders.
                    VStack(alignment: .leading, spacing: 2) {
                        if !pinnedItems.isEmpty {
                            sectionHeading("Pinned")
                                .help("Drop tabs or links here to pin them")
                                .modifier(TabDrop(key: "pinned:", dropTarget: $dropTarget, registry: registry) { ids in
                                    registry.setPinned(ids, true)
                                } openLink: { url in
                                    registry.openLink(url, pinned: true, in: browser.activeSpaceID)
                                })
                            ForEach(pinnedItems) { item in
                                switch item {
                                case .live(let entry): row(entry, ctx, reorderable: true)
                                case .dormant(let tab): dormantRow(tab)
                                }
                            }
                        }
                        if searching && matches.isEmpty && closedPins.isEmpty {
                            Text("No matching tabs").foregroundStyle(.secondary).padding(8)
                        } else {
                            if !pinnedItems.isEmpty && (!searching || !list.loose.isEmpty) {
                                sectionHeading("Unpinned").modifier(looseTabDrop("unpinned:"))
                            }
                            tabList(list, ctx, searching: searching)
                        }
                    }
                }
                .onChange(of: selectionTarget, initial: true) { _, new in
                    guard let id = new.id else { return }
                    if !matches.contains(where: { $0.id == id }) { query = "" }
                    if !new.pinned, let key = new.groupKey { collapsedGroups.remove(key) }
                    DispatchQueue.main.async { proxy.scrollTo(id) }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 4) {
                PCodeBrowserAgentActivityView(
                    browser: browser, registry: registry, assistant: browser.assistant,
                    selectedID: selectedID)
            }
        }
        .padding(9)
        .background(browser.activeSpace.tint.opacity(0.05))
        .background(.bar)
        .onExitCommand { selection.clear() }
        .onChange(of: inSpace.map(\.id)) { _, ids in selection.prune(keeping: Set(ids)) }
        .onChange(of: shown, initial: true) { _, rows in registry.setSidebarRows(rows, in: space) }
        .onChange(of: space) { _, id in registry.setSidebarRows(shown, in: id) }
    }

    private func looseTabDrop(_ key: String) -> TabDrop {
        TabDrop(key: key, dropTarget: $dropTarget, registry: registry) { ids in
            registry.move(ids, toFolder: nil)
            registry.setPinned(ids, false)
        } openLink: { url in
            registry.openLink(url, in: browser.activeSpaceID)
        }
    }

    private func closeSearch() {
        query = ""
        searchFocused = false
        searchExpanded = false
    }

    private var tabsHeader: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                if !searchExpanded {
                    Text("Tabs")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 6)
                        .quickBadge(.quick(.jump), in: browser.quickKeysWindow)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .help("Drop tabs here to take them out of their folder, or a link to open it")
                }
                Button {
                    if searchExpanded { searchFocused = true } else { searchExpanded = true }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .help("Search tabs (⇧⌘L)")
                .accessibilityLabel("Search tabs")
                if searchExpanded {
                    TextField("Search tabs", text: $query)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .focused($searchFocused)
                        .onAppear { searchFocused = true }
                        .onExitCommand { closeSearch() }
                    Button(action: closeSearch) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, 7)
                        .help("Close tab search").accessibilityLabel("Close tab search")
                }
            }
            .background(Color.primary.opacity(searchExpanded ? 0.045 : 0), in: RoundedRectangle(cornerRadius: 6))
            .modifier(looseTabDrop("tabs:"))
            Button { browser.newContextualTab() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
            .help("New tab")
            .accessibilityLabel("New tab")
        }
        .frame(height: 24)
        .animation(.easeInOut(duration: 0.15), value: searchExpanded)
        .onChange(of: searchFocused || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { _, active in
            if !active { closeSearch() }
        }
    }

    private var favoritesGrid: some View {
        PCodeBrowserFavoritesGrid(browser: browser, registry: registry, selectedID: selectedID,
                                  dropTarget: $dropTarget)
    }

    private func selectionBar(_ ctx: Rows) -> some View {
        let ids = selection.ordered(in: ctx.order)
        return HStack(spacing: 8) {
            Text(ids.count == 1 ? "1 tab selected" : "\(ids.count) tabs selected")
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
            Spacer(minLength: 0)
            Button { browser.askAgent(tabIDs: ids) } label: {
                Label("Ask Agent", systemImage: "sparkles").font(.system(size: 11, weight: .medium))
            }
            .help("Ask the agent about the selected tabs")
            Menu { organizeItems(ids) } label: { Image(systemName: "folder.badge.gearshape") }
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

    /// A quiet label over the Pinned and Tabs lists, flush with the favicons below it.
    private func sectionHeading(_ name: String) -> some View {
        Text(name)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .accessibilityAddTraits(.isHeader)
    }

    /// A folder or session header. The icon takes the favicon's slot so names line up with titles.
    private func heading(_ name: String, icon: String, count: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).frame(width: 18)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text("\(count)").monospacedDigit().foregroundStyle(.tertiary)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .frame(height: 26)
    }

    @ViewBuilder
    private func tabList(_ list: PCodeBrowserTabList, _ ctx: Rows, searching: Bool) -> some View {
        if !searching || !list.loose.isEmpty {
            rows(list.loose, ctx, reorderable: true)
        }
        ForEach(list.folders, id: \.key) { folder in
            group(folder, icon: "folder", ctx, searching: searching, reorderable: true)
                .modifier(TabDrop(key: folder.key, dropTarget: $dropTarget, registry: registry) { ids in
                    registry.move(ids, toFolder: folder.name)
                    registry.setPinned(ids, false)
                } openLink: { url in
                    registry.openLink(url, folder: folder.name, in: browser.activeSpaceID)
                })
                .contextMenu {
                    groupItems(folder)
                    Divider()
                    Button("Rename Folder…") {
                        if let name = Self.askFolderName(title: "Rename Folder", initial: folder.name) {
                            if collapsedGroups.remove(folder.key) != nil {
                                collapsedGroups.insert(PCodeBrowserTabList.folderKey(name))
                            }
                            registry.renameFolder(folder.name, to: name, in: browser.activeSpace)
                        }
                    }
                    Button("Ungroup Tabs") {
                        collapsedGroups.remove(folder.key)
                        registry.renameFolder(folder.name, to: nil, in: browser.activeSpace)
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
            browser.askAgent(tabIDs: ids)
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
                    // Searching hides the chevron but keeps its slot, so the name stays over the titles.
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 12)
                        .opacity(searching ? 0 : 1)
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

    private func rows(_ entries: [PCodeBrowserEntry], _ ctx: Rows, reorderable: Bool) -> some View {
        ForEach(entries, id: \.id) { entry in row(entry, ctx, reorderable: reorderable) }
    }

    private func row(_ entry: PCodeBrowserEntry, _ ctx: Rows, reorderable: Bool) -> some View {
        let profile = entry.store.profile(for: entry.tab)
        let foreignProfile = PCodeBrowserTabPresentation.isForeignProfile(
            profile.id, spaceProfileID: registry.profileID(in: browser.activeSpaceID)
        ) ? profile : nil
        return PCodeBrowserListRow(entry: entry, selected: selectedID == entry.id,
                            marked: selection.ids.contains(entry.id),
                            foreignProfile: foreignProfile,
                            open: { click(entry.id, ctx) },
                            pin: { registry.togglePin(entry.id) },
                            close: { browser.closeTabs([entry.id]) },
                            rename: { registry.rename(entry.id, to: $0) })
            .quickJump(
                in: browser.quickKeysWindow, title: entry.title,
                open: { browser.jumpToTab { browser.showTab(entry.id) } },
                alongside: { browser.jumpToTab { browser.showTabAlongside(entry.id) } })
            .id(entry.id)
            .draggable(PCodeBrowserTabDrag.payload(selection.targets(for: entry.id, in: ctx.order)))
            .modifier(RowDrop(enabled: reorderable, registry: registry) { ids in drop(ids, before: entry) })
            .contextMenu {
                let ids = selection.targets(for: entry.id, in: ctx.order)
                if ids.count > 1 {
                    Button("Ask Agent About \(ids.count) Tabs") { browser.askAgent(tabIDs: ids) }
                    Divider()
                    organizeItems(ids)
                    Divider()
                    Button("Copy \(ids.count) URLs") { copyURLs(ids) }
                    Button("Unload \(ids.count) Tabs") { registry.unload(ids) }
                        .disabled(!registry.entries.contains { ids.contains($0.id) && registry.canUnload($0) })
                    Button("Archive \(ids.count) Tabs") {
                        registry.archive(ids)
                        selection.clear()
                    }
                    Button("Close \(ids.count) Tabs") { close(ids) }
                } else {
                    Button("Open in Browser") { browser.showTab(entry.id) }
                    if let pane = browser.selectedPane {
                        Button("Open Beside Session") { browser.showTab(entry.id, beside: pane) }
                    }
                    if browser.canMoveTabToNewWindow(entry.id) {
                        Button("Move to New Window") { browser.openWindow(movingTab: entry.id) }
                    }
                    Button("Ask Agent About Tab") { browser.askAgent(tabIDs: [entry.id]) }
                    Divider()
                    Button("Rename Tab…") { askRename(entry.id, current: entry.title) }
                    if entry.customTitle != nil {
                        Button("Use Page Title") { registry.rename(entry.id, to: nil) }
                    }
                    Button("Add to Favourites") { registry.addFavorite(from: entry.id, in: browser.activeSpaceID) }
                        .disabled(PCodeBrowserRegistry.safeURL(entry.url) == nil)
                    organizeItems([entry.id])
                    Divider()
                    Button("Copy URL") { copyURLs([entry.id]) }.disabled(entry.url.isEmpty)
                    PCodeBrowserMuteMenuItem(tab: entry.tab)
                    Button("Unload Tab") { registry.unload([entry.id]) }
                        .disabled(!registry.canUnload(entry))
                    if entry.sessionID == nil && !entry.pinned {
                        Button("Archive Tab") { registry.archive([entry.id]) }
                    }
                    Button(entry.pinned ? "Close Tab (Stays Pinned)" : "Close Tab") { browser.closeTabs([entry.id]) }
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
        let profile = browser.globalStore.settings.profile(id: tab.profileID)
        let foreignProfile = PCodeBrowserTabPresentation.isForeignProfile(
            tab.profileID, spaceProfileID: registry.profileID(in: browser.activeSpaceID)
        ) ? profile : nil
        return PCodeBrowserDormantRow(
            tab: tab, profile: profile, foreignProfile: foreignProfile,
            open: { browser.reopenPinnedTab(tab.id) },
            unpin: { registry.forgetDormant([tab.id]) })
            .quickJump(
                in: browser.quickKeysWindow, title: tab.title,
                open: { browser.jumpToTab { browser.reopenPinnedTab(tab.id) } },
                alongside: { browser.jumpToTab { browser.reopenPinnedTab(tab.id) } })
            .id(tab.id)
            .contextMenu {
                Button("Open") { browser.reopenPinnedTab(tab.id) }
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
        let others = registry.spaces.filter { $0.id != browser.activeSpaceID }
        if !others.isEmpty && !registry.entries.contains(where: { ids.contains($0.id) && $0.sessionID != nil }) {
            Menu("Move to Space") {
                ForEach(others) { space in
                    Button(space.name) { registry.move(ids, toSpace: space.id) }
                }
            }
        }
    }

    /// Pin, folder and space actions shared by the row menu and the selection bar.
    @ViewBuilder
    private func organizeItems(_ ids: [UUID]) -> some View {
        let members = registry.entries.filter { ids.contains($0.id) }
        let noun = ids.count == 1 ? "Tab" : "\(ids.count) Tabs"
        let allPinned = !members.isEmpty && members.allSatisfy(\.pinned)
        Button(allPinned ? "Unpin \(noun)" : "Pin \(noun)") { registry.setPinned(ids, !allPinned) }
        let folders = Set(registry.entries.filter { $0.belongs(to: browser.activeSpace) }.compactMap(\.folder))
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
        spaceMenu(ids)
        if ids.count > 1 {
            Button("Group by Site") { registry.groupBySite(ids) }
                .help("File tabs that share a site into a folder named after it")
        }
    }

    private func click(_ id: UUID, _ ctx: Rows) {
        let kind = PCodeBrowserTabSelection.Click(NSApp.currentEvent?.modifierFlags ?? [])
        if selection.click(id, kind, current: selectedID, in: ctx.visible) { browser.showTab(id) }
    }

    /// Dropping onto a row files the tabs beside it: same folder, same pin state, just above it.
    private func drop(_ ids: [UUID], before target: PCodeBrowserEntry) {
        let moving = ids.filter { $0 != target.id }
        guard !moving.isEmpty else { return }
        registry.move(moving, toFolder: target.folder)
        registry.setPinned(moving, target.pinned)
        registry.reorder(moving, before: target.id)
    }

    private func copyURLs(_ ids: [UUID]) {
        let wanted = Set(ids)
        let urls = registry.entries.filter { wanted.contains($0.id) && !$0.url.isEmpty }.map(\.url)
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.joined(separator: "\n"), forType: .string)
    }

    private func close(_ ids: [UUID]) {
        browser.closeTabs(ids)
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

/// Fades a tab whose page isn't in memory (unloaded, or restored and not yet opened).
struct PCodeBrowserUnloadedDim: ViewModifier {
    @ObservedObject var tab: PCodeBrowserTab

    func body(content: Content) -> some View {
        content.opacity(tab.isUnloaded ? 0.6 : 1)
    }
}

@MainActor
private struct PCodeBrowserListRow: View {
    let entry: PCodeBrowserEntry
    let selected: Bool
    /// Part of a multi-selection, as opposed to the tab on screen.
    var marked = false
    /// Non-nil only when the tab's profile differs from the active space's profile.
    var foreignProfile: PCodeBrowserProfile? = nil
    let open: () -> Void
    var pin: (() -> Void)?
    var close: (() -> Void)?
    /// Double-clicking the row edits the title in place; an empty name goes back to the page's.
    var rename: ((String?) -> Void)?

    private struct TabButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(Color.accentColor.opacity(configuration.isPressed ? 0.22 : 0),
                            in: RoundedRectangle(cornerRadius: 6))
        }
    }

    @State private var hovered = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let subtitle = detail
        HStack(spacing: 5) {
            Button(action: click) {
                HStack(spacing: 7) {
                    PCodeBrowserSiteIcon(url: entry.url, foreignProfile: foreignProfile)
                        .overlay {
                            if selected {
                                PCodeObserved(entry.tab) { tab in
                                    if tab.isLoading {
                                        ProgressView().controlSize(.mini).background(.background, in: Circle())
                                    }
                                }
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .modifier(PCodeBrowserUnloadedDim(tab: entry.tab))
                    Spacer(minLength: 0)
                    if entry.sessionID != nil {
                        Image(systemName: "link").foregroundStyle(Color.accentColor)
                            .help(entry.sessionName ?? "Connected to session")
                    }
                }
                .padding([.vertical, .leading], 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(TabButtonStyle())
            .help([entry.title, entry.url.isEmpty ? nil : entry.url, entry.profileName, entry.sessionName]
                .compactMap { $0 }.joined(separator: "\n"))
            PCodeBrowserAudioButton(tab: entry.tab)
            // Pinned tabs sit under the Pinned heading, so the pin only shows on hover.
            if let pin, hovered {
                Button(action: pin) { Image(systemName: entry.pinned ? "pin.slash" : "pin") }
                    .foregroundStyle(.secondary)
                    .help(entry.pinned ? "Unpin tab" : "Pin tab")
            }
            if hovered, let close {
                Button(action: close) { Image(systemName: "xmark").frame(width: 14, height: 14) }
                    .help(entry.pinned ? "Close tab (it stays pinned)" : "Close tab")
            }
        }
        .font(.system(size: 10, weight: .medium))
        .buttonStyle(.plain)
        .padding(.trailing, 6)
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
        }
    }

    /// Every click goes through the row's button, so one click anywhere on the row opens the tab.
    /// A gesture on the title competed with the button's click tracking and swallowed clicks;
    /// the second click of a double-click edits the title instead (the first already opened it).
    private func click() {
        if rename != nil, let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount == 2 {
            draft = entry.customTitle ?? entry.title
            editing = true
        } else {
            open()
        }
    }

    private var background: Color {
        if selected { return Color.accentColor.opacity(0.18) }
        if marked { return Color.accentColor.opacity(0.1) }
        return Color.primary.opacity(hovered ? 0.06 : 0)
    }

    private var detail: String {
        PCodeBrowserTabPresentation.detail(
            url: entry.url,
            title: entry.title,
            project: entry.projectPath.map(browserProjectName),
            foreignProfileName: foreignProfile?.name
        )
    }
}
