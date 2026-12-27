import SwiftUI

/// Keep drafts and pins above the history budget. A selection made via search or
/// another view should never disappear behind Show More.
enum SidebarPreview {
    static let limit = 12

    static func rows<T>(_ rows: [T], budget: Int = limit, priority: (T) -> Bool, selected: (T) -> Bool) -> [T] {
        let prefix = rows.prefix(while: priority).count + budget
        guard rows.count > prefix else { return rows }
        return Array(rows.prefix(prefix)) + rows.dropFirst(prefix).filter(selected)
    }
}

struct SidebarHistoryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.leading, 24)
            .padding(.vertical, 5)
    }
}

/// Observes Peek and pending selection here rather than invalidating the whole sidebar.
struct FlatSidebarSectionsView<RowMenu: View>: View {
    let workspace: Workspace
    @ObservedObject var list: SidebarStore
    @ObservedObject var resources: Workspace.Resources
    @ObservedObject var peekTarget: PeekTargetMirror
    @ObservedObject var pendingSelection: PendingSelection
    /// Re-resolves the short-id map when a pane is retitled (`SidebarTitleDetail`).
    @ObservedObject var paneTitles: PaneTitleSignal
    let sections: [SidebarRowList.FlatSection]
    /// Every section of the view, including those drawn elsewhere (To Do's trays): forks link
    /// across them. Related here, not by the parent view, so a retitled session's links follow.
    let allSections: [SidebarRowList.FlatSection]
    let now: Date
    /// Off for a lone row of a folded tray.
    var pagesHistory = true
    @ViewBuilder var rowMenu: (SidebarRow) -> RowMenu

    @Namespace private var sessionMoves
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var todoLimit = HistoryStore.recentPageSize
    @AppStorage("PCodeSidebarPinnedCollapsed") private var pinnedCollapsed = false
    @AppStorage("PCodeSidebarUnreadCollapsed") private var unreadCollapsed = false

    /// The fold of a section that has one here. What needs the user is never folded away, and
    /// the bottom trays fold themselves.
    private func fold(_ kind: SidebarFlatSectionKind) -> Binding<Bool>? {
        switch kind {
        case .pinned: return $pinnedCollapsed
        case .unread: return $unreadCollapsed
        case .needsYou, .drafts, .running, .read, .todo, .done: return nil
        }
    }

    private func edge(_ section: SidebarRowList.FlatSection, collapsed: Binding<Bool>) -> some View {
        let facts = workspace.rowFacts
        return SidebarSectionEdge(
            kind: section.kind, count: section.entries.count,
            // Unread names itself.
            unread: section.kind == .unread ? 0 : section.entries.count { facts.isUnread($0.row) },
            collapsed: collapsed, leadingInset: 8, trailingInset: 6
        ) {
            if section.kind == .pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.6))
            } else {
                UnreadDot()
            }
        } controls: {
            EmptyView()
        }
    }

    /// Whether the section after `kind` starts with a line that has buttons, not a bare divider.
    private func nextHasEdge(after kind: SidebarFlatSectionKind, finishable: [SidebarRow]) -> Bool {
        guard let index = sections.firstIndex(where: { $0.kind == kind }),
              let next = sections.dropFirst(index + 1).first else { return false }
        return fold(next.kind) != nil || (next.kind == .todo && !finishable.isEmpty)
    }

    private func rowKeys(in kind: SidebarFlatSectionKind) -> Set<String> {
        Set(sections.first { $0.kind == kind }?.entries.map { $0.row.key } ?? [])
    }

    /// No spacing of its own: a fork's connector has to reach the row above.
    private func rows(
        _ entries: [SidebarRowList.FolderRow], in kind: SidebarFlatSectionKind,
        families: SidebarForkFamilies, selected: UUID?,
        titleDetails: [String: String]
    ) -> some View {
        let nested = families.nested(entries)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(nested.enumerated()), id: \.element.entry.row.id) { index, item in
                let entry = item.entry
                let isNested = item.nesting?.isNested == true
                let endsFamilyAbove = index > 0 && nested[index - 1].nesting?.endsFamily == true
                SidebarRowView(
                    workspace: workspace,
                    props: .make(
                        row: entry.row,
                        source: workspace,
                        isPeeked: { peekTarget.isPeeked(paneID: $0, sessionID: $1, selectedPaneID: selected) },
                        pendingRowKey: pendingSelection.rowKey,
                        now: now,
                        folderName: entry.folder,
                        folderPath: entry.folderPath,
                        forkEntry: item.nesting,
                        flatSection: kind,
                        doneAction: list.rowButton(for: entry.row),
                        titleDetail: entry.row.sessionID.flatMap { titleDetails[$0] },
                        forkLink: families.link(for: entry.row)
                    ),
                    menu: rowMenu
                )
                .equatable()
                .padding(.top, index == 0 || isNested ? 0
                    : endsFamilyAbove ? SidebarForkTree.familyBottomSpacing : 2)
                .matchedGeometryEffect(id: entry.row.key, in: sessionMoves, properties: .position)
                .transition(.identity)
            }
        }
    }

    var body: some View {
        let selected = workspace.selected
        let selectedKey = list.selectedRowKey
        let families = list.forkFamilies(allSections)
        // Track membership, not recency or hover updates. Keep the two queues distinct
        // so pinning the only unread session still triggers a move.
        let movingQueues = [rowKeys(in: .pinned), rowKeys(in: .unread), rowKeys(in: .todo)]
        let titleDetails = SidebarTitleDetail.details(
            sections.flatMap { $0.entries }, workspace: workspace, row: { $0.row }, project: { $0.folderPath })
        let finishable = sections.first { $0.kind == .todo }?.entries.map(\.row).filter(list.marksDoneWithAll) ?? []
        VStack(alignment: .leading, spacing: 6) {
            ForEach(sections, id: \.kind) { section in
                let olderCount = section.kind.pagesHistory ? list.olderCount : 0
                let count = section.entries.count + olderCount
                let budget = section.kind.pagesHistory ? list.historyLimit
                    : section.kind == .todo ? todoLimit : nil
                let fold = fold(section.kind)
                // Folded, a section still shows the open session.
                let visible = fold?.wrappedValue == true
                    ? section.entries.filter { $0.row.key == selectedKey }
                    : SidebarPreview.rows(
                        section.entries, budget: budget ?? section.entries.count,
                        priority: { entry in
                            if case .pane(let pane) = entry.row, pane.isBlank { return true }
                            return false
                        },
                        selected: { $0.row.key == selectedKey }
                    )
                // A line is enough: each row's icon already says why it is there.
                if section.kind == .todo, !finishable.isEmpty {
                    MarkAllDoneEdge(workspace: workspace, rows: finishable)
                } else if fold == nil, section.kind != sections.first?.kind {
                    Divider().padding(.horizontal, 8)
                }
                VStack(alignment: .leading, spacing: fold == nil ? 2 : 0) {
                    if let fold {
                        edge(section, collapsed: fold)
                            // Folded groups stack like rows, close to the next group's line. A plain
                            // divider has no height of its own to keep it clear.
                            .padding(.bottom, visible.isEmpty && nextHasEdge(after: section.kind, finishable: finishable) ? -6 : 0)
                    }
                    if section.kind == .todo && section.entries.isEmpty {
                        Text("Nothing to do")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 8)
                            .padding(.vertical, 4)
                    }
                    if !visible.isEmpty {
                        rows(visible, in: section.kind, families: families, selected: selected, titleDetails: titleDetails)
                            .transition(.identity)
                    }
                    if section.kind == .todo && visible.count < count {
                        let more = { todoLimit += HistoryStore.recentPageSize }
                        SidebarHistoryButton(title: "Show more (\(count - visible.count) remaining)", action: more)
                            .quickJump(in: workspace, more: "Show more", reveal: more)
                    }
                    if section.kind.pagesHistory && pagesHistory {
                        if visible.count < count {
                            SidebarHistoryButton(
                                title: "Show more (\(count - visible.count) remaining)",
                                action: list.showOlder)
                                .quickJump(in: workspace, more: "Show more", reveal: list.showOlder)
                        }
                        if list.historyLimit > SidebarPreview.limit {
                            SidebarHistoryButton(title: "Show fewer", action: list.resetHistory)
                        }
                    }
                }
                // VoiceOver hears which section a row is in: most have no header to read.
                .accessibilityElement(children: .contain)
                .accessibilityLabel(section.kind.title)
            }
        }
        .padding(.top, 2)
        .animation(reduceMotion ? nil : SidebarMotion.reorder, value: movingQueues)
    }
}

/// A list of rows from every folder, each naming its folder: the unread filter and
/// Recent. Observes Peek itself so a Peek change re-resolves the rows here, not
/// the whole sidebar.
struct CrossFolderRowsView<RowMenu: View>: View {
    let workspace: Workspace
    @ObservedObject var list: SidebarStore
    @ObservedObject var resources: Workspace.Resources
    @ObservedObject var peekTarget: PeekTargetMirror
    @ObservedObject var pendingSelection: PendingSelection
    /// Re-resolves the short-id map when a pane is retitled (`SidebarTitleDetail`).
    @ObservedObject var paneTitles: PaneTitleSignal
    let rows: [(row: SidebarRow, folder: String, folderPath: String)]
    let now: Date
    @ViewBuilder var rowMenu: (SidebarRow) -> RowMenu

    var body: some View {
        let selected = workspace.selected
        let titleDetails = SidebarTitleDetail.details(
            rows, workspace: workspace, row: { $0.row }, project: { $0.folderPath })
        // Sorted by time, so forks stay where they are and link to their relatives.
        let families = SidebarForkFamilies(
            [(nil, rows)], facts: workspace.rowFacts, selectedKey: list.selectedRowKey)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(rows, id: \.row.id) { entry in
                SidebarRowView(
                    workspace: workspace,
                    props: .make(
                        row: entry.row,
                        source: workspace,
                        isPeeked: { peekTarget.isPeeked(paneID: $0, sessionID: $1, selectedPaneID: selected) },
                        pendingRowKey: pendingSelection.rowKey,
                        now: now,
                        folderName: entry.folder,
                        folderPath: entry.folderPath,
                        doneAction: list.rowButton(for: entry.row),
                        titleDetail: entry.row.sessionID.flatMap { titleDetails[$0] },
                        forkLink: families.link(for: entry.row)
                    ),
                    menu: rowMenu
                )
                .equatable()
            }
        }
    }
}

/// The line above To Do's list, ending in a button that marks its sessions done. It sits over
/// the rows' own Done buttons.
private struct MarkAllDoneEdge: View {
    let workspace: Workspace
    let rows: [SidebarRow]
    @State private var hovering = false
    /// What the dialog asked about: rows that arrive while it is open weren't agreed to.
    @State private var asking: [SidebarRow] = []
    @State private var showing = false

    private static func sessions(_ count: Int) -> String { count == 1 ? "1 session" : "\(count) sessions" }

    private var message: String {
        let facts = workspace.rowFacts
        let unread = asking.count(where: facts.isUnread)
        let read = unread == 0 ? "" : ", and \(unread) unread \(unread == 1 ? "reply is" : "replies are") marked as read"
        return "They move to Done\(read). Pinned sessions and any waiting on you stay where they are."
    }

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
            Button {
                asking = rows
                showing = true
            } label: {
                // A list of checks: one circle would look like another row's Done button.
                Image(systemName: "checklist")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hovering ? Color.pcodeSuccess : Color.secondary.opacity(0.7))
                    .frame(width: SidebarRowLayout.doneButtonWidth, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { hovering = $0 }
            .help("Mark all done")
            .accessibilityLabel("Mark all done")
            .confirmationDialog(
                "Mark \(Self.sessions(asking.count)) done?",
                isPresented: $showing
            ) {
                Button("Mark All Done") { workspace.markAllDone(asking) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(message)
            }
        }
        .padding(.leading, 8)
        // The glyph lines up with the rows' buttons.
        .padding(.trailing, 8 - SidebarRowLayout.doneButtonOutset)
        .frame(height: 22)
    }
}
