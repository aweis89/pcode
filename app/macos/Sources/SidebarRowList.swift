import Foundation

/// Lays the sessions of the project groups out as the sidebar's rows, in every view it
/// has. Values in, rows out; the sections themselves come from `SidebarGrouping`.
enum SidebarRowList {
    /// A row in a list that crosses folders, with the folder it belongs to.
    typealias FolderRow = (row: SidebarRow, folder: String, folderPath: String)
    /// A status section across all projects, before disclosure and idle history limits.
    struct FlatSection {
        let kind: SidebarFlatSectionKind
        /// The sessions that belong here by their own status, without those listed `away`.
        var liveCount: Int
        var entries: [FolderRow]
        /// The section that rows here only for a fork relative would be in alone, by row key.
        var homes: [String: SidebarFlatSectionKind] = [:]
        /// Sessions of this section that stand with a fork relative in another one, which
        /// their `status` names.
        var away: [SidebarForkLink.Member] = []
    }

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

    /// Group By Status: the sections, each with its rows from every folder.
    /// `gathersFamilies` is off where each session is wanted under its own status.
    static func flatSections(
        _ groups: [ProjectGroup], facts: SidebarRowFacts, sticky: SidebarStickyRow?, gathersFamilies: Bool = true
    ) -> [FlatSection] {
        let (entries, candidates) = candidates(groups, facts: facts)
        return sections(
            SidebarGrouping.flatSections(candidates, sticky: sticky), of: entries, facts: facts,
            gathersFamilies: gathersFamilies)
    }

    /// The To Do view's sections. `heldKey` is the selected row while it stays in To Do,
    /// although it has become done since it was selected.
    static func todoSections(
        _ groups: [ProjectGroup], facts: SidebarRowFacts, sticky: SidebarStickyRow?,
        heldKey: String?, now: Date = Date()
    ) -> [FlatSection] {
        var (entries, candidates) = candidates(groups, facts: facts)
        for index in candidates.indices {
            let candidate = candidates[index], row = entries[index].row
            guard !candidate.isDraft, candidate.key != heldKey,
                  facts.isDone(row, activity: candidate.activity, isPinned: candidate.isStarred, now: now) else { continue }
            candidates[index].doneDate = facts.doneDate(for: row)
        }
        return sections(SidebarGrouping.todoSections(candidates, sticky: sticky), of: entries, facts: facts)
    }

    /// The sections' rows, with fork families together in the most pressing section any member
    /// is in, and forks under their parent.
    private static func sections(
        _ sections: [SidebarGrouping.FlatSection<Int>], of entries: [FolderRow], facts: SidebarRowFacts,
        gathersFamilies: Bool = true
    ) -> [FlatSection] {
        let requestCounts = sections.map(\.requestCount)
        let held = sections.lazy.compactMap(\.held).first.map { (key: entries[$0.id].row.key, live: $0.live) }
        var sections = sections.map { section in
            FlatSection(kind: section.kind, liveCount: section.liveCount, entries: section.ids.map { entries[$0] })
        }
        let families = SidebarForkFamilies(sections.map { ($0.kind, $0.entries) }, facts: facts, links: false)
        if gathersFamilies { families.gather(&sections, requestCounts: requestCounts, held: held) }
        for index in sections.indices {
            sections[index].entries = families.nested(sections[index].entries).map(\.entry)
        }
        return sections
    }

    /// Every row once, as a sorting candidate whose id is its index.
    private static func candidates(
        _ groups: [ProjectGroup], facts: SidebarRowFacts
    ) -> (entries: [FolderRow], candidates: [SidebarGrouping.Candidate<Int>]) {
        var entries: [FolderRow] = []
        var candidates: [SidebarGrouping.Candidate<Int>] = []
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
