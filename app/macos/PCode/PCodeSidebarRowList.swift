import Foundation

/// Lays the sessions of the project groups out as the sidebar's rows, in every view it
/// has. Values in, rows out; the sections themselves come from `PCodeSidebarGrouping`.
enum PCodeSidebarRowList {
    /// A row in a list that crosses folders, with the folder it belongs to.
    typealias FolderRow = (row: PCodeSidebarRow, folder: String, folderPath: String)
    /// A status section across all projects, before disclosure and idle history limits.
    typealias FlatSection = (kind: PCodeSidebarFlatSectionKind, liveCount: Int, entries: [FolderRow])

    /// One window's choices for how a folder lays out its rows.
    struct FolderLayout {
        var sortMode: PCodeSidebarSortMode
        /// Parents whose nested forks are collapsed.
        var collapsedParents: Set<String> = []
        /// Parents whose quiet forks are shown while the family is in an active section.
        var expandedActiveParents: Set<String> = []
        var foldsQuietForks = true
        /// The selected row, kept visible and in place.
        var selectedKey: String?
        var sticky: PCodeSidebarStickyRow?
    }

    /// A row's metadata string: folder name (in the unread flat list) and how long ago it last answered.
    /// Worktree names are omitted from the sidebar to keep room for titles and status icons;
    /// the active worktree stays visible in the top titlebar.
    static func sessionSubtitle(
        folderName: String? = nil, worktreeName: String? = nil, updatedDate: Date?, now: Date = Date()
    ) -> String? {
        let parts = [folderName, PCodeTime.relative(updatedDate, now: now)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Across folders

    /// Group By None: every session across all folders, drafts first, then most recent first.
    static func ungrouped(_ groups: [PCodeProjectGroup], facts: PCodeSidebarRowFacts) -> [FolderRow] {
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

    /// Group By Status: the sections, each with its rows from every folder.
    static func flatSections(
        _ groups: [PCodeProjectGroup], facts: PCodeSidebarRowFacts, sticky: PCodeSidebarStickyRow?
    ) -> [FlatSection] {
        let (entries, candidates) = candidates(groups, facts: facts)
        return sections(PCodeSidebarGrouping.flatSections(candidates, sticky: sticky), of: entries)
    }

    /// The To Do view's sections. `heldKey` is the selected row while it stays in To Do,
    /// although it has become done since it was selected.
    static func todoSections(
        _ groups: [PCodeProjectGroup], facts: PCodeSidebarRowFacts, sticky: PCodeSidebarStickyRow?,
        heldKey: String?, now: Date = Date()
    ) -> [FlatSection] {
        var (entries, candidates) = candidates(groups, facts: facts)
        for index in candidates.indices {
            let candidate = candidates[index], row = entries[index].row
            guard !candidate.isDraft, candidate.key != heldKey,
                  facts.isDone(row, activity: candidate.activity, isPinned: candidate.isStarred, now: now) else { continue }
            candidates[index].doneDate = facts.doneDate(for: row)
        }
        return sections(PCodeSidebarGrouping.todoSections(candidates, sticky: sticky), of: entries)
    }

    private static func sections(
        _ sections: [PCodeSidebarGrouping.FlatSection<Int>], of entries: [FolderRow]
    ) -> [FlatSection] {
        sections.map { section in
            (kind: section.kind, liveCount: section.liveCount, entries: section.ids.map { entries[$0] })
        }
    }

    /// Every row once, as a sorting candidate whose id is its index.
    private static func candidates(
        _ groups: [PCodeProjectGroup], facts: PCodeSidebarRowFacts
    ) -> (entries: [FolderRow], candidates: [PCodeSidebarGrouping.Candidate<Int>]) {
        var entries: [FolderRow] = []
        var candidates: [PCodeSidebarGrouping.Candidate<Int>] = []
        var seenKeys: Set<String> = []
        for group in groups {
            for row in group.visualRows where seenKeys.insert(row.key).inserted {
                candidates.append(facts.candidate(id: entries.count, row: row, in: group))
                entries.append((row: row, folder: group.name, folderPath: group.abbreviatedPath))
            }
        }
        return (entries, candidates)
    }

    /// The unread filter's flat list: unread rows from every folder, newest finished
    /// response first, with the folder each belongs to.
    static func unread(
        _ groups: [PCodeProjectGroup], facts: PCodeSidebarRowFacts, sticky: String?
    ) -> [FolderRow] {
        var byKey: [String: FolderRow] = [:]
        var candidates: [PCodeUnreadCandidate] = []
        for group in groups {
            for row in group.visualRows {
                byKey[row.key] = (row, group.name, group.abbreviatedPath)
                candidates.append(PCodeUnreadCandidate(
                    key: row.key, finishedAt: facts.responseDate(for: row), unread: facts.isUnread(row)))
            }
        }
        return PCodeUnread.filterOrder(candidates, sticky: sticky).compactMap { byKey[$0] }
    }

    /// Pure unread counter matching `PCodeSidebarStore.rows.filter(isUnread).count` without
    /// rebuilding/sorting `projectGroups` or laying out fork trees.
    static func countUnread(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        dormant: [PCodeSessionInfo],
        projectPathForDormant: (PCodeSessionInfo) -> String = { $0.normalizedProjectPath },
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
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
        for group: PCodeProjectGroup, rows: [PCodeSidebarRow],
        facts: PCodeSidebarRowFacts, sticky: PCodeSidebarStickyRow?
    ) -> [PCodeSidebarGrouping.FamilySection<Int>] {
        let candidates = rows.enumerated().map { facts.candidate(id: $0.offset, row: $0.element, in: group) }
        return PCodeSidebarGrouping.familySections(candidates, sticky: sticky)
    }

    /// Visual display items for `group`: rows and quiet-fork toggles, ordered by status
    /// section when the layout sorts `.byStatus`.
    static func folderItems(
        for group: PCodeProjectGroup, facts: PCodeSidebarRowFacts,
        order: PCodeProjectSessionOrder, layout: FolderLayout
    ) -> [PCodeSidebarFolderItem] {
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
            section: PCodeSidebarSectionKind?,
            activeIDs: Set<Int> = [],
            foldQuietBranches: Bool = false,
            preserveRootOrder: Bool = false,
            tierForRow: (Int, PCodeSidebarRow) -> Int
        ) -> [PCodeSidebarFolderItem] {
            let items: [PCodeSidebarForkTree.Item<Int>] = indices.map { idx in
                let row = rows[idx]
                return PCodeSidebarForkTree.Item(
                    id: idx,
                    sessionID: row.sessionID,
                    forkedFrom: facts.forkedFrom(for: row),
                    tier: tierForRow(idx, row),
                    title: facts.displayTitle(for: row),
                    isActive: activeIDs.contains(idx)
                )
            }
            let nodes = PCodeSidebarForkTree.layoutNodes(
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
                        PCodeSidebarForkTree.Entry(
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
        var result: [PCodeSidebarFolderItem] = []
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
