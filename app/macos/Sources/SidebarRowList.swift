import Foundation

/// Lays the sessions of the project groups out as the sidebar's rows, in every view it
/// has. Values in, rows out; the sections themselves come from `SidebarGrouping`.
enum SidebarRowList {
    /// A row in a list that crosses folders, with the folder it belongs to.
    typealias FolderRow = (row: SidebarRow, folder: String, folderPath: String)
    /// A status section across all projects, before disclosure and idle history limits.
    typealias FlatSection = (kind: SidebarFlatSectionKind, liveCount: Int, entries: [FolderRow])

    /// One window's choices for how a folder lays out its rows.
    struct FolderLayout {
        var sortMode: SidebarSortMode
        /// Parents whose nested forks are collapsed.
        var collapsedParents: Set<String> = []
        /// Parents whose quiet forks are shown while the family is in an active section.
        var expandedActiveParents: Set<String> = []
        var foldsQuietForks = true
        /// The selected row, kept visible and in place.
        var selectedKey: String?
        var sticky: SidebarStickyRow?
    }

    /// A row's metadata string: folder name (in the unread flat list) and how long ago it last answered.
    /// Worktree names are omitted from the sidebar to keep room for titles and status icons;
    /// the active worktree stays visible in the top titlebar.
    static func sessionSubtitle(
        folderName: String? = nil, worktreeName: String? = nil, updatedDate: Date?, now: Date = Date()
    ) -> String? {
        let parts = [folderName, TimeFormat.relative(updatedDate, now: now)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Across folders

    /// Group By None: every session across all folders, drafts first, then most recent first.
    static func ungrouped(_ groups: [ProjectGroup], facts: SidebarRowFacts) -> [FolderRow] {
        var seenKeys: Set<String> = []
        var entries: [(row: FolderRow, isDraft: Bool, date: Date)] = []
        for group in groups {
            let drafts = group.draftPaneIDs
            for row in group.visualRows where seenKeys.insert(row.key).inserted {
                var isDraft = false
                if case .pane(let pane) = row { isDraft = drafts.contains(pane.id) }
                entries.append((
                    (row, group.name, group.abbreviatedPath), isDraft,
                    facts.recentActivityDate(for: row) ?? .distantPast))
            }
        }
        // Stable: ties keep folder order.
        let ordered = entries.enumerated().sorted { a, b in
            if a.element.isDraft != b.element.isDraft { return a.element.isDraft }
            if a.element.date != b.element.date { return a.element.date > b.element.date }
            return a.offset < b.offset
        }
        return ordered.map(\.element.row)
    }

    /// Group By Status: the sections, each with its rows from every folder. `unreadPins` are
    /// placed in Pinned as if they were still unread.
    static func flatSections(
        _ groups: [ProjectGroup], facts: SidebarRowFacts, sticky: SidebarStickyRow?, unreadPins: Set<String> = []
    ) -> [FlatSection] {
        let (entries, candidates) = candidates(groups, facts: facts, unreadPins: unreadPins)
        return sections(SidebarGrouping.flatSections(candidates, sticky: sticky), of: entries)
    }

    /// The To Do view's sections. The selected row moves like any other.
    static func todoSections(
        _ groups: [ProjectGroup], facts: SidebarRowFacts, now: Date = Date(), unreadPins: Set<String> = []
    ) -> [FlatSection] {
        var (entries, candidates) = candidates(groups, facts: facts, unreadPins: unreadPins)
        for index in candidates.indices {
            let candidate = candidates[index], row = entries[index].row
            guard !candidate.isDraft,
                  facts.isDone(row, activity: candidate.activity, isPinned: candidate.isStarred, now: now) else { continue }
            candidates[index].doneDate = facts.doneDate(for: row)
        }
        return sections(SidebarGrouping.todoSections(candidates), of: entries)
    }

    /// Every row with a turn or command running, pinned or not, first started first.
    static func running(_ groups: [ProjectGroup], facts: SidebarRowFacts) -> [SidebarRow] {
        var (entries, candidates) = candidates(groups, facts: facts)
        for index in candidates.indices { candidates[index].isStarred = false }
        return SidebarGrouping.flatSections(candidates)
            .first { $0.kind == .running }?.ids.map { entries[$0].row } ?? []
    }

    private static func sections(
        _ sections: [SidebarGrouping.FlatSection<Int>], of entries: [FolderRow]
    ) -> [FlatSection] {
        sections.map { section in
            (kind: section.kind, liveCount: section.liveCount, entries: section.ids.map { entries[$0] })
        }
    }

    /// Every row once, as a sorting candidate whose id is its index.
    private static func candidates(
        _ groups: [ProjectGroup], facts: SidebarRowFacts, unreadPins: Set<String> = []
    ) -> (entries: [FolderRow], candidates: [SidebarGrouping.Candidate<Int>]) {
        var entries: [FolderRow] = []
        var candidates: [SidebarGrouping.Candidate<Int>] = []
        var seenKeys: Set<String> = []
        for group in groups {
            for row in group.visualRows where seenKeys.insert(row.key).inserted {
                var candidate = facts.candidate(id: entries.count, row: row, in: group)
                if candidate.isStarred, unreadPins.contains(row.key) { candidate.isUnread = true }
                candidates.append(candidate)
                entries.append((row: row, folder: group.name, folderPath: group.abbreviatedPath))
            }
        }
        return (entries, candidates)
    }

    /// The unread filter's flat list: unread rows from every folder, newest finished
    /// response first, with the folder each belongs to.
    static func unread(
        _ groups: [ProjectGroup], facts: SidebarRowFacts, sticky: String?
    ) -> [FolderRow] {
        var byKey: [String: FolderRow] = [:]
        var candidates: [UnreadCandidate] = []
        for group in groups {
            for row in group.visualRows {
                byKey[row.key] = (row, group.name, group.abbreviatedPath)
                candidates.append(UnreadCandidate(
                    key: row.key, finishedAt: facts.responseDate(for: row), unread: facts.isUnread(row)))
            }
        }
        return Unread.filterOrder(candidates, sticky: sticky).compactMap { byKey[$0] }
    }

    /// Pure unread counter matching `SidebarStore.rows.filter(isUnread).count` without
    /// rebuilding/sorting `projectGroups` or laying out fork trees.
    static func countUnread(
        panes: [SessionPane],
        projectPathForPane: (SessionPane) -> String,
        dormant: [SessionInfo],
        projectPathForDormant: (SessionInfo) -> String = { $0.normalizedProjectPath },
        history: [SessionInfo],
        detachedHostStatuses: [String: HostStatus],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String>,
        unseenIDs: Set<String>
    ) -> Int {
        var count = 0
        for pane in panes where pane.unseen { count += 1 }
        guard !unseenIDs.isEmpty else { return count }

        var openIDs = Set<String>()
        openIDs.reserveCapacity(panes.count + dormant.count)
        for pane in panes {
            if let id = pane.sessionID { openIDs.insert(id) }
        }
        for info in dormant {
            openIDs.insert(info.id)
            if unseenIDs.contains(info.id) { count += 1 }
        }

        // Only compute active project folders when an unseen recent falls in a hidden folder.
        var activeProjects: Set<String>? = nil
        func isActiveProject(_ project: String) -> Bool {
            if let cached = activeProjects { return cached.contains(project) }
            var built = Set<String>()
            for pane in panes { built.insert(projectPathForPane(pane)) }
            for info in dormant { built.insert(projectPathForDormant(info)) }
            for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] != nil {
                built.insert(info.normalizedProjectPath)
            }
            activeProjects = built
            return built.contains(project)
        }

        for info in history where unseenIDs.contains(info.id) && !openIDs.contains(info.id) {
            if detachedHostStatuses[info.id] != nil {
                count += 1
            } else {
                let project = info.normalizedProjectPath
                if starredSessionIDs.contains(info.id)
                    || !hiddenFolders.contains(project)
                    || isActiveProject(project)
                {
                    count += 1
                }
            }
        }
        return count
    }

    // MARK: Within a folder

    /// Compute conveyor-belt `FamilySection`s for `group` and its `rows`.
    static func familySections(
        for group: ProjectGroup, rows: [SidebarRow],
        facts: SidebarRowFacts, sticky: SidebarStickyRow?
    ) -> [SidebarGrouping.FamilySection<Int>] {
        let candidates = rows.enumerated().map { facts.candidate(id: $0.offset, row: $0.element, in: group) }
        return SidebarGrouping.familySections(candidates, sticky: sticky)
    }

    /// Visual display items for `group`: rows and quiet-fork toggles, ordered by status
    /// section when the layout sorts `.byStatus`.
    static func folderItems(
        for group: ProjectGroup, facts: SidebarRowFacts,
        order: ProjectSessionOrder, layout: FolderLayout
    ) -> [SidebarFolderItem] {
        let rows = group.visualRows
        let starred = group.starredSessionIDs
        let drafts = group.draftPaneIDs
        var externalTitles: [String: String] = [:]
        for row in rows {
            if let sid = row.sessionID, !sid.isEmpty {
                externalTitles[sid] = facts.displayTitle(for: row)
            }
            if let parentID = facts.forkedFrom(for: row), externalTitles[parentID] == nil {
                if let saved = facts.historyByID[parentID] {
                    externalTitles[parentID] = saved.label
                } else if let pane = facts.panes.first(where: { $0.sessionID == parentID }) {
                    externalTitles[parentID] = facts.displayTitle(for: .pane(pane))
                }
            }
        }

        func layoutNodesSubset(
            _ indices: [Int],
            section: SidebarSectionKind?,
            activeIDs: Set<Int> = [],
            foldQuietBranches: Bool = false,
            preserveRootOrder: Bool = false,
            tierForRow: (Int, SidebarRow) -> Int
        ) -> [SidebarFolderItem] {
            let items: [SidebarForkTree.Item<Int>] = indices.map { idx in
                let row = rows[idx]
                return SidebarForkTree.Item(
                    id: idx,
                    sessionID: row.sessionID,
                    forkedFrom: facts.forkedFrom(for: row),
                    tier: tierForRow(idx, row),
                    title: facts.displayTitle(for: row),
                    isActive: activeIDs.contains(idx)
                )
            }
            let nodes = SidebarForkTree.layoutNodes(
                items: items,
                collapsedParents: layout.collapsedParents,
                expandedActiveParents: layout.expandedActiveParents,
                foldQuietBranches: foldQuietBranches,
                externalParentTitles: externalTitles,
                preserveRootOrder: preserveRootOrder,
                anchorAtParent: layout.sortMode == .stable
            )
            return nodes.map { node in
                switch node {
                case .item(let entry):
                    return .row(
                        SidebarForkTree.Entry(
                            row: rows[entry.id],
                            depth: entry.depth,
                            isFork: entry.isFork,
                            isFirstSibling: entry.isFirstSibling,
                            isLastSibling: entry.isLastSibling,
                            ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                            directChildCount: entry.directChildCount,
                            totalDescendantCount: entry.totalDescendantCount,
                            isCollapsed: entry.isCollapsed,
                            collapseControl: entry.collapseControl,
                            parentTitle: entry.parentTitle
                        ),
                        section: section
                    )
                case .quietToggle(let toggle):
                    return .quietForksToggle(toggle, section: section ?? .needsYou)
                }
            }
        }

        if layout.sortMode != .byStatus {
            let stable = layout.sortMode == .stable
            let ordered = order.indices(
                rows, history: facts.historyByID, stable: stable, recentActivity: facts.recentActivityDate(for:))
            return layoutNodesSubset(ordered, section: nil) { _, row in
                if !stable, case .pane(let pane) = row, drafts.contains(pane.id) { return -1 }
                return row.sessionID.map(starred.contains) == true ? 0 : 1
            }
        }

        let sections = familySections(for: group, rows: rows, facts: facts, sticky: layout.sticky)
        var result: [SidebarFolderItem] = []
        result.reserveCapacity(rows.count)

        for section in sections {
            let isActiveSection = section.kind == .needsYou || section.kind == .running
            var visibleActiveIDs = section.activeIDs
            if let selectedKey = layout.selectedKey {
                for idx in section.ids where rows[idx].key == selectedKey {
                    visibleActiveIDs.insert(idx)
                }
            }
            let sectionItems = layoutNodesSubset(
                section.ids,
                section: section.kind,
                activeIDs: visibleActiveIDs,
                foldQuietBranches: layout.foldsQuietForks && isActiveSection,
                preserveRootOrder: true
            ) { idx, _ in
                section.memberTiers[idx] ?? 4
            }
            result.append(contentsOf: sectionItems)
        }
        return result
    }
}

/// Pure Up/Down keyboard navigation over the sidebar's currently visible sessions.
/// Skips collapsed folders and collapsed sections, preserves on-screen top-to-bottom order
/// across sections and trays, and clamps cleanly at the first and last visible rows.
enum SidebarKeyboardNavigation {
    enum Direction: Equatable {
        case up
        case down

        var delta: Int { self == .down ? 1 : -1 }
    }

    struct FlatVisibility: Equatable {
        var pinnedCollapsed: Bool = false
        /// The rows folded Pinned keeps visible, besides the selected one.
        var needingUser: Set<String> = []
        var unreadCollapsed: Bool = false
        var runningCollapsed: Bool = false
        var readCollapsed: Bool = true
        var doneCollapsed: Bool = true
        var historyLimit: Int = SidebarPreview.limit
        var todoLimit: Int = HistoryStore.recentPageSize
        /// The single row folded Read keeps visible, if any.
        var foldedReadKey: String? = nil
    }

    /// Ordered visible row keys for Status / To Do views, matching vertical on-screen order:
    /// top sections (`Pinned`, `Needs You`, `Drafts`, `Unread`, `To Do`), then `Running`,
    /// then `Read` / `Done`.
    static func visibleFlatKeys(
        sections: [(kind: SidebarFlatSectionKind, keys: [String])],
        selectedKey: String?,
        visibility: FlatVisibility
    ) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()

        func appendUnique(_ keys: [String]) {
            for key in keys where seen.insert(key).inserted {
                ordered.append(key)
            }
        }

        // 1. Top list sections
        for section in sections where ![.running, .read, .done].contains(section.kind) {
            switch section.kind {
            case .pinned:
                if visibility.pinnedCollapsed {
                    appendUnique(section.keys.filter { $0 == selectedKey || visibility.needingUser.contains($0) })
                } else {
                    appendUnique(section.keys)
                }
            case .unread:
                if visibility.unreadCollapsed {
                    appendUnique(section.keys.filter { $0 == selectedKey })
                } else {
                    appendUnique(section.keys)
                }
            case .todo:
                let visible = SidebarPreview.rows(
                    section.keys,
                    budget: visibility.todoLimit,
                    priority: { _ in false },
                    selected: { $0 == selectedKey }
                )
                appendUnique(visible)
            case .needsYou, .drafts:
                appendUnique(section.keys)
            case .running, .read, .done:
                break
            }
        }

        // 2. Running tray
        if !visibility.runningCollapsed,
           let running = sections.first(where: { $0.kind == .running }) {
            appendUnique(running.keys)
        }

        // 3. Bottom tray (Read in Status, Done in To Do)
        for section in sections where section.kind == .read || section.kind == .done {
            switch section.kind {
            case .read:
                if visibility.readCollapsed {
                    if let foldedKey = visibility.foldedReadKey, section.keys.contains(foldedKey) {
                        appendUnique([foldedKey])
                    }
                } else {
                    let visible = SidebarPreview.rows(
                        section.keys,
                        budget: visibility.historyLimit,
                        priority: { _ in false },
                        selected: { $0 == selectedKey }
                    )
                    appendUnique(visible)
                }
            case .done:
                if !visibility.doneCollapsed {
                    let visible = SidebarPreview.rows(
                        section.keys,
                        budget: visibility.historyLimit,
                        priority: { _ in false },
                        selected: { $0 == selectedKey }
                    )
                    appendUnique(visible)
                }
            default:
                break
            }
        }

        return ordered
    }

    /// Ordered visible row keys for Projects view, skipping collapsed folders and
    /// deduplicating repeated fork keys while preserving first-seen order.
    static func visibleFolderKeys(
        folders: [(path: String, rowKeys: [String])],
        collapsedFolders: Set<String>
    ) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        for folder in folders where !collapsedFolders.contains(folder.path) {
            for key in folder.rowKeys where seen.insert(key).inserted {
                ordered.append(key)
            }
        }
        return ordered
    }

    /// Ordered visible row keys for Recent (`.none`) view, respecting history budget
    /// while keeping the selected row reachable.
    static func visibleUngroupedKeys(
        keys: [String],
        selectedKey: String?,
        historyLimit: Int
    ) -> [String] {
        SidebarPreview.rows(
            keys,
            budget: historyLimit,
            priority: { _ in false },
            selected: { $0 == selectedKey }
        )
    }

    /// Next row key when stepping `direction` from `currentKey` within `visibleKeys`.
    /// Clamps at boundaries (`0` and `visibleKeys.count - 1`). When `currentKey` is nil or
    /// absent from `visibleKeys`, Down starts at the first visible row and Up starts at the last.
    static func targetKey(
        direction: Direction,
        from currentKey: String?,
        in visibleKeys: [String]
    ) -> String? {
        guard !visibleKeys.isEmpty else { return nil }
        guard let currentKey, let index = visibleKeys.firstIndex(of: currentKey) else {
            return direction == .down ? visibleKeys.first : visibleKeys.last
        }
        let nextIndex = min(max(index + direction.delta, 0), visibleKeys.count - 1)
        return visibleKeys[nextIndex]
    }
}
