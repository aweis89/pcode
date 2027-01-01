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

/// Empty-state note for Status and To Do when the top list has no rows,
/// distinguishing truly zero sessions from sessions tucked into bottom trays.
enum SidebarFlatEmptyState: Equatable {
    case empty
    case caughtUp(summary: String)

    var text: String {
        switch self {
        case .empty:
            return "No sessions yet"
        case .caughtUp(let summary):
            return summary
        }
    }

    static func resolve(
        groupMode: SidebarGroupMode,
        sections: [(kind: SidebarFlatSectionKind, count: Int)],
        olderCount: Int = 0
    ) -> SidebarFlatEmptyState? {
        let topHasRows = sections.contains {
            ![.running, .read, .done].contains($0.kind) && $0.count > 0
        }
        guard !topHasRows else { return nil }

        let runningCount = sections.first { $0.kind == .running }?.count ?? 0
        let readCount = (sections.first { $0.kind == .read }?.count ?? 0)
            + (groupMode == .status ? olderCount : 0)
        let doneCount = (sections.first { $0.kind == .done }?.count ?? 0)
            + (groupMode == .todo ? olderCount : 0)

        var trayParts: [String] = []
        if runningCount > 0 { trayParts.append("\(runningCount) running") }
        if readCount > 0 { trayParts.append("\(readCount) in Read") }
        if doneCount > 0 { trayParts.append("\(doneCount) in Done") }

        guard !trayParts.isEmpty else { return .empty }
        let lead = groupMode == .todo ? "Nothing to do" : "All caught up"
        return .caughtUp(summary: "\(lead) · \(trayParts.joined(separator: ", "))")
    }

    static func resolve(
        groupMode: SidebarGroupMode,
        flatSections: [SidebarRowList.FlatSection],
        olderCount: Int = 0
    ) -> SidebarFlatEmptyState? {
        resolve(
            groupMode: groupMode,
            sections: flatSections.map { ($0.kind, max($0.liveCount, $0.entries.count)) },
            olderCount: olderCount
        )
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
    let now: Date
    /// Off for the one row of folded Read.
    var pagesHistory = true
    @ViewBuilder var rowMenu: (SidebarRow) -> RowMenu

    @Namespace private var sessionMoves
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var todoLimit = HistoryStore.recentPageSize
    @AppStorage(SidebarStore.pinnedCollapsedKey) private var pinnedCollapsed = false
    @AppStorage(SidebarStore.unreadCollapsedKey) private var unreadCollapsed = false

    /// The fold of a section that has one here. What needs the user is never folded away, not
    /// even in Pinned, and the bottom trays fold themselves.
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
            if section.kind == .unread, section.entries.contains(where: { facts.canMarkCompletedRead($0.row) }) {
                Button {
                    let current = workspace.rowFacts
                    for entry in section.entries where current.canMarkCompletedRead(entry.row) {
                        workspace.setUnread(false, row: entry.row)
                    }
                } label: {
                    Image(systemName: "envelope.open.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.pcodeSuccess)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Mark Completed as Read · Only verified changes in Unread")
                .accessibilityLabel("Mark Completed as Read")
            }
        }
    }

    /// Whether the section after `kind` starts with a line that has buttons, not a bare divider.
    private func nextHasEdge(after kind: SidebarFlatSectionKind, canMarkAllDone: Bool) -> Bool {
        guard let index = sections.firstIndex(where: { $0.kind == kind }),
              let next = sections.dropFirst(index + 1).first else { return false }
        return fold(next.kind) != nil || (next.kind == .todo && canMarkAllDone)
    }

    private var readMove: SidebarReadMove { list.readMove }

    private func rowTransition(_ key: String, in kind: SidebarFlatSectionKind) -> AnyTransition {
        switch kind {
        case .unread: AnyTransition(SidebarReadMoveTransition(move: readMove, key: key))
        case .read where !pagesHistory: AnyTransition(SidebarReadArrivalTransition(move: readMove, key: key))
        default: .identity
        }
    }

    private func rowKeys(in kind: SidebarFlatSectionKind) -> Set<String> {
        Set(sections.first { $0.kind == kind }?.entries.map { $0.row.key } ?? [])
    }

    /// Unread's last row takes its group with it, and SwiftUI then runs only the group's transition.
    private func leaving(
        _ section: SidebarRowList.FlatSection, _ entries: [SidebarRowList.FolderRow], fades: Bool
    ) -> AnyTransition? {
        guard section.kind == .unread else { return nil }
        return AnyTransition(SidebarReadMoveTransition(
            move: readMove, key: entries.count == 1 ? entries[0].row.key : nil, fadesOtherwise: fades))
    }

    private func rows(
        _ entries: [SidebarRowList.FolderRow], in kind: SidebarFlatSectionKind,
        families: ForkFamilies, selected: UUID?,
        titleDetails: [String: String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(entries, id: \.row.id) { entry in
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
                        flatSection: kind,
                        doneAction: list.rowButton(for: entry.row),
                        titleDetail: entry.row.sessionID.flatMap { titleDetails[$0] },
                        forkMark: families.mark(for: entry.row.sessionID)
                    ),
                    menu: rowMenu
                )
                .equatable()
                .matchedGeometryEffect(id: entry.row.key, in: sessionMoves, properties: .position)
                .transition(rowTransition(entry.row.key, in: kind))
            }
        }
    }

    var body: some View {
        let selected = workspace.selected
        let selectedKey = list.selectedRowKey
        let facts = workspace.rowFacts
        let families = ForkFamilies(facts)
        // Track membership, not recency or hover updates. Keep the two queues distinct
        // so pinning the only unread session still triggers a move.
        let movingQueues = [
            rowKeys(in: .pinned), rowKeys(in: .unread), rowKeys(in: .todo), pagesHistory ? [] : rowKeys(in: .read),
        ]
        let titleDetails = SidebarTitleDetail.details(
            sections.flatMap { $0.entries }, workspace: workspace, row: { $0.row }, project: { $0.folderPath })
        let canMarkAllDone = sections.first { $0.kind == .todo }?.entries.contains { list.marksDoneWithAll($0.row) } == true
        VStack(alignment: .leading, spacing: 6) {
            ForEach(sections, id: \.kind) { section in
                let olderCount = section.kind.pagesHistory ? list.olderCount : 0
                let count = section.entries.count + olderCount
                let budget = section.kind.pagesHistory ? list.historyLimit
                    : section.kind == .todo ? todoLimit : nil
                let fold = fold(section.kind)
                // Folded, a section still shows the open session, and Pinned what needs the user.
                let visible = fold?.wrappedValue == true
                    ? section.entries.filter {
                        $0.row.key == selectedKey || (section.kind == .pinned && facts.needsUser($0.row))
                    }
                    : SidebarPreview.rows(
                        section.entries, budget: budget ?? section.entries.count,
                        priority: { entry in
                            if case .pane(let pane) = entry.row, pane.isBlank { return true }
                            return false
                        },
                        selected: { $0.row.key == selectedKey }
                    )
                // A line is enough: each row's icon already says why it is there.
                if section.kind == .todo, canMarkAllDone {
                    MarkAllDoneEdge(workspace: workspace)
                } else if fold == nil, section.kind != sections.first?.kind {
                    Divider().padding(.horizontal, 8)
                }
                VStack(alignment: .leading, spacing: fold == nil ? 2 : 0) {
                    if let fold {
                        edge(section, collapsed: fold)
                            // Folded groups stack like rows, close to the next group's line. A plain
                            // divider has no height of its own to keep it clear.
                            .padding(.bottom, visible.isEmpty && nextHasEdge(after: section.kind, canMarkAllDone: canMarkAllDone) ? -6 : 0)
                    }
                    // With nothing pinned either, `SidebarFlatEmptyState` says so.
                    if section.kind == .todo && section.entries.isEmpty && sections.count > 1 {
                        Text("Nothing to do")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 8)
                            .padding(.vertical, 4)
                    }
                    if !visible.isEmpty {
                        rows(visible, in: section.kind, families: families, selected: selected, titleDetails: titleDetails)
                            .transition(leaving(section, visible, fades: false) ?? .identity)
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
                .transition(leaving(section, section.entries, fades: true) ?? .opacity)
            }
        }
        .padding(.top, 2)
        .animation(
            reduceMotion ? nil
                : SidebarMotion.reorder.delay(readMove.key == nil ? 0 : Motion.scaled(Motion.readMoveGapDelay)),
            value: movingQueues)
        // A pin moves within its section as its status changes.
        .animation(
            reduceMotion ? nil : SidebarMotion.reorder,
            value: sections.first { $0.kind == .pinned }?.entries.map(\.row.key) ?? [])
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
        let families = ForkFamilies(workspace.rowFacts)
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
                        forkMark: families.mark(for: entry.row.sessionID)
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
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
            Button(action: workspace.reviewAllDone) {
                // A list of checks: one circle would look like another row's Done button.
                Image(systemName: "checklist")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hovering ? Color.pcodeSuccess : Color.secondary.opacity(0.7))
                    .frame(width: SidebarRowLayout.doneButtonWidth, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false) // The sidebar's options menu has it too.
            .onHover { hovering = $0 }
            .help("Mark All Done…")
            .accessibilityLabel("Mark All Done")
        }
        .padding(.leading, 8)
        // The glyph lines up with the rows' buttons.
        .padding(.trailing, 8 - SidebarRowLayout.doneButtonOutset)
        .frame(height: 22)
    }
}
