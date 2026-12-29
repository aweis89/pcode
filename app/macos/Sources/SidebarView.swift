import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: Workspace
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = ShortcutStore.shared
    let folderDrag: SidebarFolderDragState
    @ObservedObject private var extensions = ExtensionStore.shared
    @AppStorage(WorkspaceSurface.orderKey) private var surfaceOrder = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    /// Kept here because the list unmounts under search, and an open sheet may hold edits.
    @State private var workTarget: WorkTarget?
    @Binding var spaceEditor: SpaceDraft?
    let onEditProjectSettings: (ProjectGroup) -> Void

    private var sidebarHeader: some View {
        let tabs = workspace.tabs(order: surfaceOrder)
        return VStack(spacing: 6) {
            if tabs.count > 1 {
                SpaceSwitcher(workspace: workspace, spaces: tabs, compact: false)
            }
            HStack(spacing: 2) {
                newConversationButton
                searchButton
                SidebarSessionControls(
                    workspace: workspace, list: workspace.sidebarList, resources: workspace.resources,
                    searching: workspace.sessionSearch.isActive)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 5)
        .padding(.bottom, 3)
    }

    private var newConversationButton: some View {
        Button { workspace.newSession() } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.pencil")
                    .font(SidebarActionRow.iconFont)
                    .frame(width: SidebarActionRow.iconWidth)
                NothingUnreadNotice(trigger: workspace.sidebarList.nothingUnreadSignal) {
                    ViewThatFits(in: .horizontal) {
                        Text("New Conversation").fixedSize()
                        Text("New").fixedSize()
                    }
                    .font(SidebarActionRow.labelFont)
                }
            }
            .foregroundStyle(Color.accentColor)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SidebarActionRowStyle())
        .quickCornerBadge(.quick(.newSession), in: workspace, rise: 3)
        .help(newConversationHelp)
        .accessibilityLabel(newConversationLabel)
        .accessibilityHint("Command N")
    }

    private var searchButton: some View {
        let searching = workspace.sessionSearch.isActive
        return SidebarIconButton(
            searching ? "xmark" : "magnifyingglass",
            help: searching
                ? "Close search and remember this query (Esc clears, then closes)"
                : ShortcutAction.findSession.help("Search sessions and open tabs"),
            active: searching
        ) {
            if searching { workspace.endSessionSearch() } else { workspace.beginSessionSearch() }
        }
        .accessibilityLabel(searching ? "Close search" : "Search sessions and open tabs")
    }

    /// Names where ⌘N will start the session, so the target is never a guess.
    private var newConversationHelp: String {
        workspace.selectedPane.map { "New conversation in \(workspace.projectName(for: $0)) (⌘N)" }
            ?? "Choose a project for a new conversation (⌘N)"
    }

    /// VoiceOver's name for the same button, with the home folder's "~" in words.
    private var newConversationLabel: String {
        guard let project = workspace.selectedPane.map(workspace.projectName(for:)) else { return "New Conversation" }
        return "New Conversation in \(project == "~" ? "Home" : project)"
    }

    var body: some View {
        VStack(spacing: 0) {
            sidebarHeader
            if !workspace.sessionSearch.isActive {
                SidebarActiveFilterBar(list: workspace.sidebarList)
            }
            ContinueFailedOffer(workspace: workspace)
            Group {
                if workspace.sessionSearch.isActive {
                    SessionSearchPanel(workspace: workspace, search: workspace.sessionSearch)
                } else {
                    SidebarSessionList(
                        workspace: workspace, folderDrag: folderDrag, spaceEditor: $spaceEditor, workTarget: $workTarget,
                        onEditProjectSettings: onEditProjectSettings)
                        .equatable()
                }
            }
            .modifier(SpaceSwipeOffset(swipe: workspace.activeSpaceSwipe))
            Divider().opacity(0.5)
            SpaceBar(workspace: workspace, spaces: workspace.spaceStore, editor: $spaceEditor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(surfaceColors.frame)
        .sheet(item: $workTarget) { target in
            WorkTypesSheet(workspace: workspace, target: target).id(target.id)
        }
        .background(SwipeMarker.workspace(workspace))
        .onHover {
            workspace.sidebar.hoverChanged($0)
            // A row archived or scrolled away under the pointer never reports its exit.
            if !$0 {
                workspace.columnSpotlight.clear(.hovered)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.accentColor.opacity(isDropTargeted ? 0.8 : 0), lineWidth: 2)
                .padding(2)
                .allowsHitTesting(false)
        )
        .onDrop(
            of: [.fileURL],
            delegate: SidebarFolderDropDelegate(
                isTargeted: $isDropTargeted,
                onAddFolder: { workspace.addFolder($0) }
            )
        )
        .onChange(of: isDropTargeted) { _, targeted in workspace.sidebar.isDropTargeted = targeted }
        .onDisappear {
            isDropTargeted = false
            workspace.sidebar.isDropTargeted = false
            folderDrag.end()
        }
    }
}

/// Validates and extracts dropped directory URLs for the sidebar.
/// Non-directory files are rejected during drop validation so macOS shows the standard
/// no-drop cursor instead of highlighting the sidebar and silently ignoring the drop.
enum SidebarFolderDrop {
    /// Directory paths from `urls`, preserving order and deduplicating.
    static func directoryPaths(from urls: [URL], fileManager: FileManager = .default) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for url in urls where url.isFileURL {
            let path = url.standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    /// File URLs exposed synchronously on `pasteboard`.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }

    /// Synchronously extract valid directory paths from `pasteboard`.
    static func directoryPaths(on pasteboard: NSPasteboard, fileManager: FileManager = .default) -> [String] {
        directoryPaths(from: fileURLs(on: pasteboard), fileManager: fileManager)
    }

    /// Returns true only when the drag carries at least one directory.
    /// When the pasteboard already exposes file URLs (standard Finder / app drags),
    /// non-directory files are rejected synchronously; if no URLs are readable yet,
    /// falls back to `UTType.folder` conformance.
    static func canAccept(
        pasteboard: NSPasteboard = NSPasteboard(name: .drag),
        hasFolderProvider: Bool = false,
        fileManager: FileManager = .default
    ) -> Bool {
        let urls = fileURLs(on: pasteboard)
        if !urls.isEmpty {
            return !directoryPaths(from: urls, fileManager: fileManager).isEmpty
        }
        return hasFolderProvider
    }
}

@MainActor
private struct SidebarFolderDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onAddFolder: @MainActor (String) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.fileURL]) else { return false }
        return SidebarFolderDrop.canAccept(
            hasFolderProvider: info.hasItemsConforming(to: [.folder])
        )
    }

    func dropEntered(info: DropInfo) {
        isTargeted = validateDrop(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let valid = validateDrop(info: info)
        if isTargeted != valid { isTargeted = valid }
        return DropProposal(operation: valid ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let pasteboard = NSPasteboard(name: .drag)
        let pasteboardURLs = SidebarFolderDrop.fileURLs(on: pasteboard)
        if !pasteboardURLs.isEmpty {
            let directories = SidebarFolderDrop.directoryPaths(from: pasteboardURLs)
            guard !directories.isEmpty else { return false }
            for path in directories {
                onAddFolder(path)
            }
            return true
        }
        guard info.hasItemsConforming(to: [.folder]) else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        let addFolder = onAddFolder
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                Task { @MainActor in
                    for path in SidebarFolderDrop.directoryPaths(from: [url]) {
                        addFolder(path)
                    }
                }
            }
        }
        return true
    }
}

/// Filter and view options. They are about the session list, so they are off while search
/// covers it.
private struct SidebarSessionControls: View {
    let workspace: Workspace
    @ObservedObject var list: SidebarStore
    /// For the project groups and unread counts.
    @ObservedObject var resources: Workspace.Resources
    @ObservedObject private var shortcuts = ShortcutStore.shared
    let searching: Bool

    var body: some View {
        SidebarFilterControl(
            projects: list.projectGroups,
            filter: list.activeProjectFilter,
            unreadOnly: $list.unreadFilterOn,
            unreadCount: list.filteredUnreadCount,
            onChange: list.setProjectFilter
        )
        .modifier(Nudge(trigger: list.nothingUnreadSignal))
        .disabled(searching)
        SidebarOptionsControl(
            groupMode: list.groupMode,
            sortMode: list.sortMode,
            unreadOnly: list.unreadFilterOn,
            hideInactive: $list.hideInactiveProjects,
            onSelectGroup: {
                list.unreadFilterOn = false
                list.setGroupMode($0)
            },
            onSelectSort: {
                list.unreadFilterOn = false
                list.setSortMode($0)
            },
            onMarkAllDone: list.unreadFilterOn || list.rowsToMarkDone.isEmpty ? nil : workspace.confirmMarkAllDone,
            onAddProject: { workspace.openDirectoryPicker() }
        )
        .disabled(searching)
    }
}

/// One of the header's icon buttons.
struct SidebarIconButton: View {
    let systemName: String
    let help: String
    let active: Bool
    let action: () -> Void

    init(_ systemName: String, help: String, active: Bool = false, action: @escaping () -> Void) {
        self.systemName = systemName
        self.help = help
        self.active = active
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(SidebarHeaderIcon.font)
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .sidebarHeaderIconFrame()
        }
        .buttonStyle(ChromeToggleStyle(active: active))
        .help(help)
        .accessibilityLabel(WorkspaceView.accessibilityLabel(fromHelp: help))
    }
}

/// The sessions, in whichever view is chosen, with Done, Read or Archived pinned below.
///
/// It watches the window's list store and what every window shares, not the workspace, so
/// showing another surface, tab or split doesn't lay out every row again. The store also
/// speaks for the selection and the Space. Anything else read off `workspace` while drawing
/// goes stale unless one of these publishes it.
private struct SidebarSessionList: View, Equatable {
    let workspace: Workspace
    @ObservedObject private var list: SidebarStore
    @ObservedObject private var resources: Workspace.Resources
    @ObservedObject private var folderHeights: FolderHeights
    @ObservedObject private var taskBoard = TaskBoardVisibility.shared
    let folderDrag: SidebarFolderDragState
    @Binding var spaceEditor: SpaceDraft?
    @Binding var workTarget: WorkTarget?
    let onEditProjectSettings: (ProjectGroup) -> Void
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("PCodeSidebarDoneCollapsed") private var doneCollapsed = true
    @AppStorage(SidebarStore.statusNoteKey) private var statusNote = ""
    @AppStorage("PCodeSidebarDoneHeight") private var doneCustomHeight: Double = 0
    @AppStorage(SidebarStore.readCollapsedKey) private var readCollapsed = true
    @AppStorage("PCodeSidebarReadHeight") private var readCustomHeight: Double = 0
    @AppStorage("PCodeSidebarReadLevel") private var readLevel = SidebarReadLevel.belowRunning
    @AppStorage(RunningTray.collapsedKey) private var runningCollapsed = false
    @AppStorage(SidebarStore.pinnedCollapsedKey) private var pinnedCollapsed = false
    @AppStorage(SidebarStore.unreadCollapsedKey) private var unreadCollapsed = false
    /// The height of all the list's rows, kept up only while Read is open.
    @State private var listHeight: CGFloat = 0
    @State private var layoutHeight: CGFloat = 0
    /// `RunningFooter.revealedRowKey`, forgotten when another session is selected.
    @State private var revealedRunningKey: String?
    @State private var heightCache = SidebarHeightCache()
    @State private var keyboardRevealSignal = 0
    @FocusState private var listFocused: Bool

    init(workspace: Workspace, folderDrag: SidebarFolderDragState, spaceEditor: Binding<SpaceDraft?>,
         workTarget: Binding<WorkTarget?>, onEditProjectSettings: @escaping (ProjectGroup) -> Void) {
        self.workspace = workspace
        list = workspace.sidebarList
        resources = workspace.resources
        folderHeights = workspace.sidebarList.folderHeights
        self.folderDrag = folderDrag
        _spaceEditor = spaceEditor
        _workTarget = workTarget
        self.onEditProjectSettings = onEditProjectSettings
    }

    /// The sidebar above redraws with the workspace; that alone is no reason to redraw this.
    /// The bindings, only written here, and the closure are the window's own and never change.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.folderDrag === rhs.folderDrag
    }

    /// The section folded away at the bottom of the current view, if it has one.
    private var trayKind: SidebarFlatSectionKind? {
        guard !list.unreadFilterOn else { return nil }
        switch list.groupMode {
        case .todo: return .done
        case .status: return .read
        case .project, .none: return nil
        }
    }

    private func trayCollapsed(_ kind: SidebarFlatSectionKind) -> Binding<Bool> {
        kind == .done ? $doneCollapsed : $readCollapsed
    }

    private func trayHeight(_ kind: SidebarFlatSectionKind) -> Binding<Double> {
        kind == .done ? $doneCustomHeight : $readCustomHeight
    }

    var body: some View {
        let trayKind = trayKind
        let trayOpen = trayKind.map { !trayCollapsed($0).wrappedValue } ?? false
        let customHeight = trayKind.map { trayHeight($0).wrappedValue } ?? 0
        let sections = trayKind == nil ? [] : list.flatSections()
        let running = sections.filter { $0.kind == .running }
        let hasRunningTray = running.first.map { !$0.entries.isEmpty } == true
        let _ = list.readMove.sync(sections)
        SidebarFooterLayout(
            footerCustomHeight: trayOpen && customHeight > 0 ? CGFloat(customHeight) : nil,
            readLevel: trayOpen && trayKind == .read ? readLevel : nil
        ) {
            sessionList(showsOverflowLine: trayKind != nil && !hasRunningTray && !trayOpen)
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    trayKind == .read ? geometry.contentSize.height : 0
                } action: { _, height in
                    heightCache.list = height
                    if trayOpen { listHeight = height }
                }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topTrailing) {
                    QuickBadge(workspace: workspace, command: .quick(.jump))
                        .fixedSize()
                        .padding(.trailing, 10)
                }
            if hasRunningTray, let runningSection = running.first {
                runningFooter(running, liveCount: runningSection.liveCount)
            }
            VStack(spacing: 0) {
                if let trayKind {
                    trayFooter(
                        trayKind, of: sections,
                        runningRows: hasRunningTray ? (runningCollapsed ? 0 : running.flatMap(\.entries).count) : nil)
                        .id(trayKind)
                } else if !resources.sessionHistory.archivedHistory.isEmpty {
                    ArchivedSessionsFooter(count: resources.sessionHistory.archivedHistory.count) {
                        workspace.presentArchivedSessions()
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            heightCache.height = height
            // Only invalidate the session list when an expanded tray needs the container height.
            if trayOpen, abs(height - layoutHeight) > 0.5 {
                layoutHeight = height
            }
        }
        .onChange(of: trayOpen) { _, isOpen in
            guard isOpen else { return }
            if abs(heightCache.height - layoutHeight) > 0.5 { layoutHeight = heightCache.height }
            listHeight = heightCache.list
        }
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress { press in
            handleKeyPress(press)
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
              workspace.window?.isKeyWindow == true,
              !workspace.sessionSearch.isActive,
              workspace.window?.attachedSheet == nil,
              !(workspace.window?.firstResponder is NSTextView) else {
            return .ignored
        }
        switch press.key {
        case .upArrow:
            return stepSelection(.up) ? .handled : .ignored
        case .downArrow:
            return stepSelection(.down) ? .handled : .ignored
        case .return:
            guard let pane = workspace.selectedPane else { return .ignored }
            if press.phase == .down { pane.focusInput() }
            return .handled
        default:
            return .ignored
        }
    }

    private func stepSelection(_ direction: SidebarKeyboardNavigation.Direction) -> Bool {
        let (visibleKeys, rowsByKey) = visibleNavigationRows()
        guard !visibleKeys.isEmpty else { return false }
        let currentKey = list.selectedRowKey
        guard let nextKey = SidebarKeyboardNavigation.targetKey(
            direction: direction,
            from: currentKey,
            in: visibleKeys
        ) else { return false }
        if workspace.peek.isShowing {
            workspace.peek.dismiss()
        }
        if nextKey != currentKey, let targetRow = rowsByKey[nextKey] {
            let previousSuppress = workspace.suppressNextSelectFocus
            workspace.suppressNextSelectFocus = true
            defer { workspace.suppressNextSelectFocus = previousSuppress }
            workspace.activate(targetRow)
            keyboardRevealSignal += 1
            DispatchQueue.main.async {
                if !workspace.sessionSearch.isActive {
                    listFocused = true
                }
            }
        }
        return true
    }

    private func visibleNavigationRows() -> (keys: [String], rowsByKey: [String: SidebarRow]) {
        let selectedKey = list.selectedRowKey
        var rowsByKey: [String: SidebarRow] = [:]
        if list.unreadFilterOn {
            let rows = list.unreadFilterRows.map(\.row)
            for row in rows where rowsByKey[row.key] == nil { rowsByKey[row.key] = row }
            return (rows.map(\.key), rowsByKey)
        }
        switch list.groupMode {
        case .status, .todo:
            let sections = list.flatSections()
            for section in sections {
                for entry in section.entries where rowsByKey[entry.row.key] == nil {
                    rowsByKey[entry.row.key] = entry.row
                }
            }
            let readEntries = sections.first { $0.kind == .read }?.entries ?? []
            let foldedReadKey = list.groupMode == .status && readCollapsed
                ? list.readMove.peekFoldedRow(of: readEntries, open: selectedKey)?.row.key
                : nil
            let visibility = SidebarKeyboardNavigation.FlatVisibility(
                pinnedCollapsed: pinnedCollapsed,
                unreadCollapsed: unreadCollapsed,
                runningCollapsed: runningCollapsed,
                readCollapsed: readCollapsed,
                doneCollapsed: doneCollapsed,
                historyLimit: list.historyLimit,
                foldedReadKey: foldedReadKey
            )
            let keys = SidebarKeyboardNavigation.visibleFlatKeys(
                sections: sections.map { ($0.kind, $0.entries.map(\.row.key)) },
                selectedKey: selectedKey,
                visibility: visibility
            )
            return (keys, rowsByKey)
        case .none:
            let rows = list.ungroupedRows.map(\.row)
            for row in rows where rowsByKey[row.key] == nil { rowsByKey[row.key] = row }
            let keys = SidebarKeyboardNavigation.visibleUngroupedKeys(
                keys: rows.map(\.key),
                selectedKey: selectedKey,
                historyLimit: list.historyLimit
            )
            return (keys, rowsByKey)
        case .project:
            let collapsed = list.collapsedFolders
            var folders: [(path: String, rowKeys: [String])] = []
            for group in list.folderGroups {
                if collapsed.contains(group.path) {
                    folders.append((group.path, []))
                    continue
                }
                let items = list.folderDisplayItems(for: group)
                let rowKeys = items.compactMap { item -> String? in
                    guard let row = item.rowEntry?.row else { return nil }
                    if rowsByKey[row.key] == nil { rowsByKey[row.key] = row }
                    return row.key
                }
                folders.append((group.path, rowKeys))
            }
            let keys = SidebarKeyboardNavigation.visibleFolderKeys(
                folders: folders,
                collapsedFolders: collapsed
            )
            return (keys, rowsByKey)
        }
    }

    private struct SidebarFolderLayoutSnapshot {
        let itemsByPath: [String: [SidebarFolderItem]]
        let orderKeysByPath: [String: [String]]
        let autoFitOrderSignature: [String: [String]]
        let groups: [ProjectGroup]
        let collapsed: Set<String>
        let customHeightPaths: [String]
    }

    private func sidebarFolderLayoutSnapshot() -> SidebarFolderLayoutSnapshot {
        let groups = list.folderGroups
        let collapsed = list.collapsedFolders
        let customHeights = folderHeights.custom
        var itemsByPath: [String: [SidebarFolderItem]] = [:]
        var orderKeysByPath: [String: [String]] = [:]
        var autoFitOrderSignature: [String: [String]] = [:]
        itemsByPath.reserveCapacity(groups.count)
        orderKeysByPath.reserveCapacity(groups.count)
        for group in groups where !collapsed.contains(group.path) {
            let items = list.folderDisplayItems(for: group)
            let keys = items.map(\.orderKey)
            itemsByPath[group.path] = items
            orderKeysByPath[group.path] = keys
            if customHeights[group.path] == nil {
                autoFitOrderSignature[group.path] = keys
            }
        }
        return SidebarFolderLayoutSnapshot(
            itemsByPath: itemsByPath,
            orderKeysByPath: orderKeysByPath,
            autoFitOrderSignature: autoFitOrderSignature,
            groups: groups,
            collapsed: collapsed,
            customHeightPaths: customHeights.keys.sorted()
        )
    }

    /// `showsOverflowLine` is for To Do and Status, whose folded tray can sit right below the list. Running
    /// draws its own top edge.
    private func sessionList(showsOverflowLine: Bool) -> some View {
        SidebarAgeClock { now in
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 2) {
                        if list.unreadFilterOn {
                            unreadList(now: now)
                        } else if list.groupMode != .project, !list.activeProjectFilter.isEmpty,
                                  list.filteredProjectGroups.allSatisfy({ $0.visualRows.isEmpty }) {
                            // Only Projects has a folder header to show for a project with no sessions.
                            Button("No sessions. Show all projects") { list.setProjectFilter([]) }
                                .buttonStyle(.plain)
                                .padding(8)
                        } else if list.groupMode == .status || list.groupMode == .todo {
                            if list.groupMode == .status, statusNote == "pending" {
                                StatusNote(
                                    onUseToDo: {
                                        statusNote = "seen"
                                        list.setGroupMode(.todo)
                                    },
                                    onClose: { statusNote = "seen" })
                            }
                            flatList(now: now)
                        } else if list.groupMode == .none {
                            let rows = list.ungroupedRows
                            let selectedKey = list.selectedRowKey
                            let visible = SidebarPreview.rows(
                                rows, budget: list.historyLimit,
                                priority: { _ in false }, selected: { $0.row.key == selectedKey })
                            CrossFolderRowsView(
                                workspace: workspace,
                                list: list,
                                resources: resources,
                                peekTarget: workspace.peekTargetMirror,
                                pendingSelection: workspace.pendingSelection,
                                paneTitles: workspace.paneTitles,
                                rows: visible,
                                now: now,
                                rowMenu: { rowMenu($0) }
                            )
                            if visible.count < rows.count || list.olderCount > 0 {
                                SidebarHistoryButton(title: "Show older sessions", action: list.showOlder)
                                    .quickJump(
                                        in: workspace, more: "Show older sessions",
                                        reveal: list.showOlder)
                            }
                        } else {
                            let layout = sidebarFolderLayoutSnapshot()
                            let paths = layout.groups.map(\.path)
                            if paths.isEmpty && list.hideInactiveProjects {
                                Button("Show inactive projects") { list.hideInactiveProjects = false }
                                    .buttonStyle(.plain)
                                    .padding(8)
                            }
                            // Animate auto-fit expanded folders at the folder-list level so section-header
                            // changes glide the resize divider and lower folders in sync. Suppress the
                            // spring when folders collapse/expand or switch to/from custom heights.
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(layout.groups) { group in
                                    folderSection(
                                        group,
                                        displayItems: layout.itemsByPath[group.path] ?? [],
                                        orderKeys: layout.orderKeysByPath[group.path] ?? [],
                                        sectionPaths: paths,
                                        now: now
                                    )
                                }
                            }
                            // Inner `.animation(nil, value:)` modifiers override the outer spring so
                            // collapsing/expanding folders or toggling custom heights stays instant.
                            .animation(nil, value: layout.collapsed)
                            .animation(nil, value: layout.customHeightPaths)
                            .animation(reduceMotion ? nil : SidebarMotion.reorder, value: layout.autoFitOrderSignature)
                        }
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 12)
                }
                .sidebarOverflowLine(enabled: showsOverflowLine)
                // The rebuilt list keeps the old pixel offset, which can leave the selected
                // row off screen: bring it back into view in the new grouping.
                .onChange(of: list.groupMode) { _, _ in
                    guard SidebarScrollTarget.shouldReveal(
                        unreadFilterOn: list.unreadFilterOn,
                        hasSelection: workspace.selectedPane != nil) else { return }
                    // Two hops: the new list mounts, then a folded Running tray holding the
                    // selection unfolds (its `onAppear`). Scrolling from the marker's own
                    // `onAppear` instead would still race layout and would fire on every
                    // selection, not just a regroup. Best effort: a selected row inside a
                    // collapsed project folder isn't mounted, so nothing scrolls.
                    DispatchQueue.main.async {
                        DispatchQueue.main.async { proxy.scrollTo(SidebarScrollTarget.selectedRowID) }
                    }
                }
                .onChange(of: list.selectedRowKey) { _, key in
                    if key != revealedRunningKey { revealedRunningKey = nil }
                }
                // Following a fork link is asking where the relative is.
                .onChange(of: list.revealSelectionSignal) { _, _ in
                    if let trayKind, let key = list.selectedRowKey,
                       list.flatSections().contains(where: { section in
                           section.kind == trayKind && section.entries.contains { $0.row.key == key }
                       }) {
                        if trayKind == .read {
                            var state = SidebarReadLevel.TrayState(
                                level: readLevel,
                                customHeight: readCustomHeight,
                                collapsed: readCollapsed
                            )
                            state.reopenForReveal()
                            readCustomHeight = state.customHeight
                            readCollapsed = state.collapsed
                        } else {
                            trayCollapsed(trayKind).wrappedValue = false
                        }
                    }
                    DispatchQueue.main.async {
                        DispatchQueue.main.async { proxy.scrollTo(SidebarScrollTarget.selectedRowID) }
                    }
                }
                .onChange(of: keyboardRevealSignal) { _, _ in
                    DispatchQueue.main.async { proxy.scrollTo(SidebarScrollTarget.selectedRowID) }
                }
            }
        }
    }

    private func folderSection(
        _ group: ProjectGroup,
        displayItems: [SidebarFolderItem],
        orderKeys: [String],
        sectionPaths: [String],
        now: Date
    ) -> some View {
        FolderSectionView(
            workspace: workspace,
            list: list,
            readState: resources.readState,
            height: folderHeights.custom[group.path] ?? FolderHeights.autoFit,
            folderDrag: folderDrag,
            group: group,
            displayItems: displayItems,
            orderKeys: orderKeys,
            sectionPaths: sectionPaths,
            now: now,
            sidebarBackground: surfaceColors.frame,
            folderMenu: { folderMenu(group, sectionPaths: sectionPaths) },
            rowMenu: { rowMenu($0) }
        )
    }

    /// Status or To Do across all projects.
    @ViewBuilder
    private func flatList(now: Date) -> some View {
        let sections = list.flatSections()
        let shown = sections.filter { ![.running, .read, .done].contains($0.kind) } // Those have trays.
        if let emptyState = SidebarFlatEmptyState.resolve(
            groupMode: list.groupMode,
            flatSections: sections,
            olderCount: list.olderCount
        ) {
            Text(emptyState.text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 8)
                .padding(.trailing, 8)
                .padding(.vertical, 4)
                .accessibilityLabel(emptyState.text)
        }
        flatSections(shown, now: now)
    }

    /// The running sessions, anchored above Done or Read: they need nothing from the user, and
    /// here they don't move the rows that do.
    private func runningFooter(
        _ running: [SidebarRowList.FlatSection],
        liveCount: Int
    ) -> some View {
        let selectedKey = list.selectedRowKey
        let selectedRunningKey = selectedKey.flatMap { key in
            running.contains { $0.entries.contains { $0.row.key == key } } ? key : nil
        }
        return RunningFooter(
            count: liveCount, rows: running.flatMap(\.entries), selectedRowKey: selectedRunningKey,
            revealedRowKey: $revealedRunningKey, workspace: workspace
        ) { rows in
            SidebarAgeClock { now in
                flatSections([(kind: .running, liveCount: rows.count, entries: rows)], now: now)
                    .padding(.leading, 6)
                    .padding(.trailing, 8)
                    .padding(.bottom, 6)
            }
        }
    }

    /// To Do's finished sessions or Status's read ones, where the other views have Archived.
    private func trayFooter(
        _ kind: SidebarFlatSectionKind,
        of allSections: [SidebarRowList.FlatSection],
        runningRows: Int?
    ) -> some View {
        let archived = resources.sessionHistory.archivedHistory.count
        let facts = workspace.rowFacts
        let tray = allSections.filter { $0.kind == kind }
        let older = list.olderCount
        // Done is what the user put away. Read fills by itself, so it keeps one session in view.
        let kept = kind == .read
            ? list.readMove.foldedRow(of: tray.first?.entries ?? [], open: list.selectedRowKey) : nil
        let foldedRow: [SidebarRowList.FlatSection] = kept.map { [(kind: kind, liveCount: 1, entries: [$0])] } ?? []
        return TrayFooter(
            kind: kind,
            count: (tray.first?.liveCount ?? 0) + older,
            unread: tray.reduce(0) { $0 + $1.entries.count { facts.isUnread($0.row) } },
            arrivals: list.readMove.arrivals,
            arrivedKey: kind == .read ? list.readMove.key : nil,
            selectedRowKey: list.selectedRowKey,
            hasRunningTray: runningRows != nil,
            revealSignal: list.revealSelectionSignal + keyboardRevealSignal,
            collapsed: trayCollapsed(kind),
            customHeight: trayHeight(kind),
            containerHeight: layoutHeight,
            levels: kind == .read
                ? .init(level: $readLevel, listHeight: listHeight, runningRows: runningRows, measured: heightCache) : nil,
            onResizeStateChange: { resizing in
                workspace.sidebar.isResizing = resizing
                if !resizing { workspace.sidebar.scheduleHideIfPointerOutside() }
            }
        ) {
            SidebarAgeClock { now in
                VStack(alignment: .leading, spacing: 2) {
                    if tray.isEmpty, older > 0 {
                        SidebarHistoryButton(title: "Show more (\(older) remaining)", action: list.showOlder)
                            .quickJump(in: workspace, more: "Show more", reveal: list.showOlder)
                    } else if tray.isEmpty {
                        Text(kind == .done ? "Nothing done yet" : "Nothing read yet")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 8)
                            .padding(.vertical, 4)
                    }
                    flatSections(tray, now: now)
                    if archived > 0 {
                        ArchivedSessionsFooter(count: archived) { workspace.presentArchivedSessions() }
                    }
                }
                .padding(.leading, 6)
                .padding(.trailing, 8)
                .padding(.bottom, 6)
            }
        } foldedRow: {
            if !foldedRow.isEmpty {
                SidebarAgeClock { now in
                    flatSections(foldedRow, now: now, pagesHistory: false)
                        .padding(.leading, 6)
                        .padding(.trailing, 8)
                        .padding(.bottom, 6)
                }
            }
        }
    }

    private func flatSections(
        _ sections: [SidebarRowList.FlatSection],
        now: Date,
        pagesHistory: Bool = true
    ) -> some View {
        FlatSidebarSectionsView(
            workspace: workspace,
            list: list,
            resources: resources,
            peekTarget: workspace.peekTargetMirror,
            pendingSelection: workspace.pendingSelection,
            paneTitles: workspace.paneTitles,
            sections: sections,
            now: now,
            pagesHistory: pagesHistory,
            rowMenu: { rowMenu($0) }
        )
    }

    /// The unread filter: one flat list, each row naming its folder.
    @ViewBuilder
    private func unreadList(now: Date) -> some View {
        let rows = list.unreadFilterRows
        if rows.isEmpty {
            UnreadEmptyState(filter: SidebarFilterControl.title(
                projects: list.projectGroups, filter: list.activeProjectFilter)) {
                list.unreadFilterOn = false
                list.setProjectFilter([])
            }
        } else {
            CrossFolderRowsView(
                workspace: workspace,
                list: list,
                resources: resources,
                peekTarget: workspace.peekTargetMirror,
                pendingSelection: workspace.pendingSelection,
                paneTitles: workspace.paneTitles,
                rows: rows,
                now: now,
                rowMenu: { rowMenu($0) }
            )
        }
    }

    @ViewBuilder private func folderMenu(_ group: ProjectGroup, sectionPaths: [String]) -> some View {
        Button("New Session") { workspace.newSession(directory: group.path) }
        Button("Open in Conductor") { workspace.openConductor(forProject: group.path) }
        if taskBoard.enabled {
            Button("Add Task to Backlog…") { workspace.openQuickAddTask(for: group.path) }
            Button("Open Task Board") { workspace.openBoard(for: group.path) }
        }
        Button("New Schedule…") { workspace.presentNewSchedule(projectPath: group.path) }
        Button("Project Settings…") { onEditProjectSettings(group) }
        ProjectSpaceMenu(workspace: workspace, spaces: workspace.spaceStore,
                              editor: $spaceEditor, path: group.path)
        if let first = sectionPaths.first, first != group.path {
            Button("Move to Top") {
                resources.sessionHistory.moveFolder(
                    group.path, relativeTo: first, edge: .before,
                    visiblePaths: list.folderGroups.map(\.path))
            }
        }
        if folderHeights.custom[group.path] != nil {
            Button("Reset Section Height") { list.resetFolderHeight(for: group.path) }
        }
        Divider()
        Button("Reveal in Finder") { SystemActions.reveal(group.path) }
        Button("Copy Path") { SystemActions.copy(group.path) }
        let hide = group.hideState
        if hide != .hidden {
            Divider()
            Button(hide.menuTitle) { workspace.removeFolder(group.path) }
                .disabled(hide != .available)
        }
    }

    /// The context and … menu of any session row.
    ///
    /// The right-click menu is built with the row body, which is skipped while the row's
    /// `SidebarRowProps` are equal: any workspace state read here to decide what the
    /// menu shows must also be in `SidebarRowProps.State`, or the menu goes stale.
    @ViewBuilder private func rowMenu(_ row: SidebarRow) -> some View {
        switch row {
        case .pane(let pane): openMenu(pane)
        case .dormant(let info): dormantMenu(info)
        case .hosted(let hosted): hostedMenu(hosted)
        case .recent(let info): recentMenu(info)
        }
    }

    @ViewBuilder private func readStateItem(_ row: SidebarRow) -> some View {
        let unread = workspace.isUnread(row)
        Button {
            workspace.setUnread(!unread, row: row)
        } label: {
            Label(unread ? "Mark as Read" : "Mark as Unread", systemImage: unread ? "circle" : "circle.fill")
        }
    }

    @ViewBuilder private func doneItem(_ row: SidebarRow) -> some View {
        if let action = list.doneAction(for: row) {
            Button { workspace.setDone(action == .markDone, row: row) } label: {
                Label(action.title, systemImage: action.symbol)
            }
        }
    }

    private func showWorkTypes(_ row: SidebarRow) {
        workspace.peek.dismiss(restoreFocus: false)
        workTarget = WorkTarget(row, in: workspace)
    }

    private func workItem(_ row: SidebarRow) -> some View {
        Button { showWorkTypes(row) } label: {
            Label("Work Types…", systemImage: "list.bullet.rectangle")
        }
    }

    @ViewBuilder private func scheduleItem(_ row: SidebarRow) -> some View {
        Button {
            workspace.presentNewSchedule(forSession: row)
        } label: {
            Label("Schedule a Prompt…", systemImage: "clock")
        }
    }

    @ViewBuilder private func errorStateItem(_ row: SidebarRow) -> some View {
        let resolution = workspace.statusResolution(for: row)
        if resolution.hasUnderlyingFailure {
            let acknowledged = resolution.isFailureAcknowledged
            Button {
                workspace.setErrorAcknowledged(!acknowledged, row: row)
            } label: {
                Label(
                    acknowledged ? "Restore Error" : "Clear Error",
                    systemImage: acknowledged ? "exclamationmark.circle" : "checkmark.circle")
            }
        }
    }

    @ViewBuilder private func openMenu(_ pane: SessionPane) -> some View {
        if pane.id != workspace.selected {
            Button {
                if !workspace.peekSession(pane) { NSSound.beep() }
            } label: {
                Label("Peek", systemImage: "eye")
            }
            Divider()
        }
        readStateItem(.pane(pane))
        doneItem(.pane(pane))
        errorStateItem(.pane(pane))
        workItem(.pane(pane))
        if let id = pane.sessionID {
            let pinned = resources.sessionHistory.isStarred(id)
            Button {
                workspace.toggleStar(id)
            } label: {
                Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
            }
            // Resolved on click: rows (and this menu) re-render only when their props
            // change, so a target built here could carry a stale title or directory.
            if !id.isEmpty {
                Button {
                    if let target = workspace.forkTarget(for: pane) { workspace.presentForkSheet(target) }
                } label: {
                    Label("Fork Session…", systemImage: "arrow.triangle.branch")
                }
            }
            scheduleItem(.pane(pane))
        }
        Divider()
        Button("Close Session") { workspace.requestClose(pane) }
        if pane.sessionID != nil {
            Button { workspace.archive(pane: pane) } label: {
                Label("Archive Session", systemImage: "archivebox")
            }
        }
        Divider()
        Button("Reveal Directory in Finder") { SystemActions.reveal(pane.directory) }
        if let id = pane.sessionID {
            Button("Copy Session ID") { SystemActions.copy(id) }
        }
    }

    @ViewBuilder private func dormantMenu(_ info: SessionInfo) -> some View {
        Button {
            workspace.peek.peekFromMenu(workspace.peekTarget(for: info))
        } label: {
            Label("Peek", systemImage: "eye")
        }
        Divider()
        readStateItem(.dormant(info))
        doneItem(.dormant(info))
        errorStateItem(.dormant(info))
        let pinned = resources.sessionHistory.isStarred(info.id)
        Button {
            workspace.toggleStar(info.id)
        } label: {
            Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            workspace.presentForkSheet(workspace.forkTarget(for: info))
        } label: {
            Label("Fork Session…", systemImage: "arrow.triangle.branch")
        }
        workItem(.dormant(info))
        scheduleItem(.dormant(info))
        Divider()
        Button("Close Session") { workspace.closeDormant(info.id) }
        Button { workspace.archive(info: info) } label: {
            Label("Archive Session", systemImage: "archivebox")
        }
        Divider()
        Button("Reveal Directory in Finder") { SystemActions.reveal(info.workspace) }
        Button("Copy Session ID") { SystemActions.copy(info.id) }
    }

    @ViewBuilder private func hostedMenu(_ hosted: HostedSession) -> some View {
        Button {
            workspace.peek.peekFromMenu(workspace.peekTarget(for: hosted))
        } label: {
            Label("Peek", systemImage: "eye")
        }
        Button("Attach") { workspace.open(hosted.info) }
        Divider()
        readStateItem(.hosted(hosted))
        doneItem(.hosted(hosted))
        errorStateItem(.hosted(hosted))
        let pinned = resources.sessionHistory.isStarred(hosted.id)
        Button {
            workspace.toggleStar(hosted.id)
        } label: {
            Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            workspace.presentForkSheet(workspace.forkTarget(for: hosted.info))
        } label: {
            Label("Fork Session…", systemImage: "arrow.triangle.branch")
        }
        workItem(.hosted(hosted))
        scheduleItem(.hosted(hosted))
        Divider()
        Button("Reveal Directory in Finder") { SystemActions.reveal(hosted.info.workspace) }
        Button("Copy Session ID") { SystemActions.copy(hosted.id) }
    }

    @ViewBuilder private func recentMenu(_ info: SessionInfo) -> some View {
        Button {
            workspace.peek.peekFromMenu(workspace.peekTarget(for: info))
        } label: {
            Label("Peek", systemImage: "eye")
        }
        Button("Open") { workspace.open(info) }
        Divider()
        readStateItem(.recent(info))
        doneItem(.recent(info))
        errorStateItem(.recent(info))
        let pinned = resources.sessionHistory.isStarred(info.id)
        Button {
            workspace.toggleStar(info.id)
        } label: {
            Label(pinned ? "Unpin Session" : "Pin Session", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            workspace.presentForkSheet(workspace.forkTarget(for: info))
        } label: {
            Label("Fork Session…", systemImage: "arrow.triangle.branch")
        }
        workItem(.recent(info))
        scheduleItem(.recent(info))
        Button { workspace.archive(info: info) } label: {
            Label("Archive Session", systemImage: "archivebox")
        }
        Divider()
        Button("Reveal Directory in Finder") { SystemActions.reveal(info.workspace) }
        Button("Copy Session ID") { SystemActions.copy(info.id) }
    }
}

/// Shown once to people whose sidebar was on To Do only because that was the default.
private struct StatusNote: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let onUseToDo: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your sidebar now sorts itself")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(surfaceColors.foreground.opacity(0.9))
            Text("Sessions move to Read, at the bottom, once you've read them. There is nothing to check off.")
                .font(.system(size: 11))
                .foregroundStyle(surfaceColors.foreground.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Got It", action: onClose)
                Button("Use To Do View", action: onUseToDo)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(surfaceColors.foreground.opacity(0.06)))
        .padding(.bottom, 6)
    }
}

/// Next/Previous Unread found nothing: a short-lived "Nothing unread" in place of the header's
/// label each time `trigger` changes. It shows under Reduce Motion too (fading rather
/// than nudging), so the cue isn't motion alone; VoiceOver hears it from the workspace.
private struct NothingUnreadNotice<Label: View>: View {
    let trigger: Int
    @ViewBuilder let label: Label
    @State private var shownFor: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            if shownFor != nil {
                // The words fit the default sidebar width; a narrower one gets a checkmark.
                ViewThatFits(in: .horizontal) {
                    Text(Unread.nothingUnreadNotice)
                        .fixedSize()
                    Image(systemName: "checkmark.circle")
                }
                .font(.system(size: 11, weight: .medium))
                // Grey even in an accent-coloured button, where `.secondary` is a paler accent.
                .foregroundStyle(Color.secondary)
                .transition(.opacity)
                // The workspace announces it; this copy is for sight.
                .accessibilityHidden(true)
            } else {
                label.transition(.opacity)
            }
        }
        .onChange(of: trigger) { token in
            withAnimation(reduceMotion ? nil : Animation.easeOut(duration: Motion.scaled(0.12))) { shownFor = token }
            DispatchQueue.main.asyncAfter(deadline: .now() + Unread.nothingUnreadNoticeSeconds) {
                guard shownFor == token else { return }
                withAnimation(reduceMotion ? nil : Animation.easeOut(duration: Motion.scaled(0.2))) { shownFor = nil }
            }
        }
    }
}

/// A brief sideways nudge each time `trigger` changes: "nothing to go to".
private struct Nudge: ViewModifier {
    let trigger: Int
    @State private var offset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            .onChange(of: trigger) { _ in
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: Motion.scaled(0.07))) { offset = 4 }
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.scaled(0.07)) {
                    withAnimation(.spring(response: Motion.scaled(0.22), dampingFraction: 0.45)) { offset = 0 }
                }
            }
    }
}

/// One session row of any kind: its title, subtitle, status and unread state, wired to
/// the workspace. Shared by the folder sections and the flat unread list.
///
/// It draws only `props`, which its list resolves, and compares them (`.equatable()`):
/// it doesn't observe the workspace or Peek, so a selection or Peek change redraws just
/// the rows it touches. `workspace` is held only for the actions.
struct SidebarRowView<RowMenu: View>: View, Equatable {
    let workspace: Workspace
    let props: SidebarRowProps
    var onToggleForkCollapse: (() -> Void)? = nil
    /// Whether this copy carries the selected-row scroll marker: false on a folder's
    /// duplicate of a row, so the marker's id stays unique.
    var isScrollAnchor = true
    @ViewBuilder var menu: (SidebarRow) -> RowMenu
    @Environment(\.sidebarRowHost) private var host
    @Environment(\.colorScheme) private var colorScheme

    /// Closures are left out: they act on `props.row` and the workspace, which don't change
    /// while the props are equal.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.props == rhs.props && lhs.isScrollAnchor == rhs.isScrollAnchor
    }

    private var row: SidebarRow { props.row }
    private var state: SidebarRowProps.State { props.state }

    var body: some View {
        // Concrete container + identity transitions keep the outer ForEach relocation transition
        // from firing when a session wakes in place from `.recent`/`.dormant`/`.hosted` -> `.pane`.
        ZStack {
            switch row {
            case .pane(let pane): paneRow(pane).transition(.identity)
            case .dormant(let info): sessionRow(
                onSelect: clicked,
                onTogglePin: { workspace.toggleStar(info.id) },
                onArchive: { workspace.archive(info: info) },
                peekTarget: { workspace.peekTarget(for: info) }
            ).transition(.identity)
            case .hosted(let hosted): sessionRow(
                onSelect: clicked,
                onTogglePin: { workspace.toggleStar(hosted.id) },
                onArchive: nil,
                peekTarget: { workspace.peekTarget(for: hosted) }
            ).transition(.identity)
            case .recent(let info): sessionRow(
                onSelect: clicked,
                onTogglePin: { workspace.toggleStar(info.id) },
                onArchive: { workspace.archive(info: info) },
                peekTarget: { workspace.peekTarget(for: info) }
            ).transition(.identity)
            }
        }
        .background {
            // A scroll target only, so the row's own identity is untouched.
            if state.isSelected && isScrollAnchor {
                Color.clear.id(SidebarScrollTarget.selectedRowID)
            }
            if host.focusedKey == row.key {
                RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                    .fill(SidebarStyle.selectionFill(colorScheme: colorScheme))
            }
        }
        .quickJump(
            in: workspace, title: workspace.rowFacts.displayTitle(for: row),
            clearsAge: props.forkEntry?.isNested == true || (state.folderName == nil && state.flatSection == nil),
            open: { workspace.choose(row) }, alongside: { workspace.openAlongside(row) })
    }

    private var reviewButton: SidebarReviewButton? {
        guard let badge = state.review, let id = state.sessionID else { return nil }
        return SidebarReviewButton(badge: badge, compact: props.forkEntry?.isNested == true) {
            if badge.isWarning { workspace.dismissWarning(row: row) } else { workspace.showReview(sessionID: id) }
        }
    }

    @ViewBuilder private var rowActions: some View {
        if let id = state.sessionID, !id.isEmpty {
            if state.canOpenReview {
                Button("Open Review…") { workspace.showReview(sessionID: id) }
            }
            Picker("Session Review", selection: Binding(
                get: { state.reviewOverride },
                set: { workspace.setReviewOverride($0, sessionID: id) }
            )) {
                Text("Use Project Setting").tag(ReviewMode?.none)
                ForEach(ReviewMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(Optional(mode))
                }
            }
            .pickerStyle(.menu)
            Divider()
        }
        if state.forkMark != nil, let id = state.sessionID {
            Button { workspace.forkTree.toggle(for: id, from: nil, atPointer: true) } label: {
                Label("Show Fork Family", systemImage: ForkTree.symbol)
            }
        }
        if !state.isSelected {
            OpenAlongsideMenuItem(workspace: workspace, row: row)
        }
        menu(row)
    }

    private func showForks(from button: NSView?) {
        if let id = state.sessionID { workspace.forkTree.toggle(for: id, from: button, alignment: .leading) }
    }

    private func peekHover(_ target: PeekTarget, _ hovering: Bool) {
        guard let place = host.peekPlace else { return }
        workspace.peek.rowHoverChanged(target, hovering: hovering, in: place)
    }

    private func markDone() {
        if state.doneAction == .markRead {
            workspace.setUnread(false, row: row)
        } else {
            workspace.setDone(state.doneAction == .markDone, row: row)
        }
    }

    private func clicked() {
        if NSEvent.modifierFlags.contains(.command) {
            workspace.openAlongside(row)
        } else {
            workspace.choose(row)
        }
        host.opened()
    }

    @ViewBuilder
    private func paneRow(_ pane: SessionPane) -> some View {
        let sessionID = state.sessionID
        let (info, now): (SessionInfo?, Date) = {
            if case .pane(let info, let now) = state.content { return (info, now) }
            return (nil, Date())
        }()
        let archive: (() -> Void)? = sessionID.map { _ in { workspace.archive(pane: pane) } }
        PaneRow(
            pane: pane,
            info: info,
            activity: state.resolution.activity,
            runningCommands: state.resolution.runningCommands,
            quiet: state.resolution.isQuiet,
            failureHelp: state.resolution.failureReason,
            attention: state.resolution.attention,
            onDismissAttention: { workspace.dismissAttention(row: row) },
            traffic: state.traffic,
            reviewButton: reviewButton,
            now: now,
            activitySince: state.activitySince,
            folderName: state.folderName,
            folderPath: state.folderPath,
            isSelected: state.isSelected,
            isPeeked: state.isPeeked,
            isPinned: state.isPinned,
            scheduleTitle: state.scheduleTitle,
            forkEntry: props.forkEntry,
            flatSection: state.flatSection,
            titleDetail: state.titleDetail,
            forkMark: state.forkMark,
            onShowForks: showForks,
            onSelect: clicked,
            onOpenSandbox: { workspace.showPanel(.gui, of: pane) },
            // Read the id on click: closures aren't compared by the row's `==`.
            onTogglePin: sessionID.map { _ in { if let id = pane.sessionID { workspace.toggleStar(id) } } },
            onToggleForkCollapse: onToggleForkCollapse,
            onMarkRead: state.doneAction == .markRead ? nil : { workspace.setUnread(false, row: .pane(pane)) },
            onArchive: state.doneAction?.finishes == true ? nil : archive,
            doneAction: state.doneAction,
            onDone: markDone,
            onHoverChange: { hovering in
                // On screen already, so there is nothing to Peek at: point out its column instead.
                let inSplit = workspace.hasSessionPlace(pane.id)
                if !hovering {
                    workspace.columnSpotlight.hide(pane.id, .hovered)
                } else if inSplit {
                    workspace.columnSpotlight.show(pane.id, .hovered)
                } else {
                    workspace.columnSpotlight.clear(.hovered)
                }
                guard !inSplit else { return }
                // A new draft has no saved transcript to preview in a second window.
                if hovering, workspace.otherOwner(of: pane) != nil, workspace.info(for: pane) == nil { return }
                peekHover(workspace.peekTarget(for: pane), hovering)
            }
        ) { rowActions }
            .contextMenu { rowActions }
    }

    /// A dormant (open, no pcode running yet: started in a pane when selected), hosted or
    /// recent session.
    @ViewBuilder
    private func sessionRow(
        onSelect: @escaping () -> Void,
        onTogglePin: @escaping () -> Void,
        onArchive: (() -> Void)?,
        peekTarget: @escaping () -> PeekTarget
    ) -> some View {
        let row = row
        let (title, subtitle, ageText): (String, String?, String?) = {
            if case .session(let title, let subtitle, let ageText) = state.content { return (title, subtitle, ageText) }
            return ("", nil, nil)
        }()
        SessionRow(
            title: title,
            subtitle: subtitle,
            folderName: state.folderName,
            folderPath: state.folderPath,
            model: row.savedModel,
            ageText: ageText,
            activity: state.resolution.activity,
            runningCommands: state.resolution.runningCommands,
            quiet: state.resolution.isQuiet,
            failureHelp: state.resolution.failureReason,
            attention: state.resolution.attention,
            onDismissAttention: { workspace.dismissAttention(row: row) },
            traffic: state.traffic,
            reviewButton: reviewButton,
            unread: state.unread,
            isSelected: state.isSelected,
            isPeeked: state.isPeeked,
            isPinned: state.isPinned,
            scheduleTitle: state.scheduleTitle,
            forkEntry: props.forkEntry,
            flatSection: state.flatSection,
            titleDetail: state.titleDetail,
            forkMark: state.forkMark,
            onShowForks: showForks,
            onSelect: onSelect,
            onTogglePin: onTogglePin,
            onToggleForkCollapse: onToggleForkCollapse,
            onMarkRead: state.doneAction == .markRead ? nil : { workspace.setUnread(false, row: row) },
            // One finishing button at a time; Archive stays in the row's menu.
            onArchive: state.doneAction?.finishes == true ? nil : onArchive,
            doneAction: state.doneAction,
            onDone: markDone,
            onHoverChange: { hovering in
                if hovering { workspace.columnSpotlight.clear(.hovered) }
                peekHover(peekTarget(), hovering)
            }
        ) { rowActions }
            .contextMenu { rowActions }
    }
}

/// Refreshes relative sidebar ages every 30s only while the sidebar is visible,
/// avoiding a permanent `TimelineView` in the root SwiftUI graph.
private struct SidebarAgeClock<Content: View>: View {
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    @State private var now = Date()
    @ViewBuilder var content: (Date) -> Content

    var body: some View {
        content(now)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if onScreen { now = Date() }
            }
            .task(id: onScreen) {
                guard onScreen else { return }
                now = Date()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30), tolerance: .seconds(5))
                    guard !Task.isCancelled else { break }
                    now = Date()
                }
            }
    }
}
