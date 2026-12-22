import Foundation

/// Builds the sidebar's folders and the sessions in each from values, with no workspace.
enum PCodeProjectGroupBuilder {
    /// Collect visible folders in discovery order, regardless of session activity.
    static func folderCandidates(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        pinnedFolders: [String],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String> = [],
        dormant: [PCodeSessionInfo] = []
    ) -> [String] {
        let openIDs = Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
        var paths: [String] = []
        var seen: Set<String> = []
        func register(_ path: String) {
            if seen.insert(path).inserted { paths.append(path) }
        }
        for path in pinnedFolders where !hiddenFolders.contains(path) { register(path) }
        for info in history where !openIDs.contains(info.id) {
            let project = info.normalizedProjectPath
            guard !hiddenFolders.contains(project) || starredSessionIDs.contains(info.id)
                || detachedHostStatuses[info.id] != nil else { continue }
            register(project)
        }
        for pane in panes { register(projectPathForPane(pane)) }
        for info in dormant { register(info.normalizedProjectPath) }
        return paths
    }

    /// Sidebar folders keep their saved positions across activity changes.
    /// Within each folder, starred sessions sort first, open panes sort by session creation time
    /// descending, and hosted/recent sessions sort by last active descending.
    static func groups(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        pinnedFolders: [String],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String> = [],
        remainingRecentCounts: [String: Int] = [:],
        sortDateForPane: ((PCodeSessionPane) -> Date)? = nil,
        dormant: [PCodeSessionInfo] = [],
        isBlankPane: (PCodeSessionPane) -> Bool = { $0.isBlank },
        activityForRow: ((PCodeSidebarRow) -> PCodeSessionPane.Activity)? = nil,
        folderOrder: [String] = [],
        profileName: ((UUID) -> String?)? = nil
    ) -> [PCodeProjectGroup] {
        let openIDs = Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))

        var openByProject: [String: [PCodeSessionPane]] = [:]
        for pane in panes {
            let project = projectPathForPane(pane)
            openByProject[project, default: []].append(pane)
        }
        var dormantByProject: [String: [PCodeSessionInfo]] = [:]
        for info in dormant {
            let project = info.normalizedProjectPath
            dormantByProject[project, default: []].append(info)
        }
        var hostedByProject: [String: [PCodeHostedSession]] = [:]
        for info in history where !openIDs.contains(info.id) {
            guard let host = detachedHostStatuses[info.id] else { continue }
            let project = info.normalizedProjectPath
            hostedByProject[project, default: []].append(PCodeHostedSession(info: info, host: host))
        }
        var recentByProject: [String: [PCodeSessionInfo]] = [:]
        for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let project = info.normalizedProjectPath
            let hasStarred = starredSessionIDs.contains(info.id)
            guard hasStarred || !hiddenFolders.contains(project) || openByProject[project] != nil
                || dormantByProject[project] != nil || hostedByProject[project] != nil else { continue }
            recentByProject[project, default: []].append(info)
        }

        let candidates = folderCandidates(
            panes: panes,
            projectPathForPane: projectPathForPane,
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            dormant: dormant
        )
        let order = PCodeFolderOrdering.orderedPaths(candidates: candidates, savedOrder: folderOrder)

        return order.map { path in
            // A blank pane (a draft, `PCodeBlankPane`) leads its project's open rows.
            let sortedOpen = (openByProject[path] ?? []).sorted { lhs, rhs in
                let lhsBlank = isBlankPane(lhs)
                if lhsBlank != isBlankPane(rhs) { return lhsBlank }
                let lhsStarred = lhs.sessionID.map(starredSessionIDs.contains) == true
                let rhsStarred = rhs.sessionID.map(starredSessionIDs.contains) == true
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = sortDateForPane?(lhs) ?? lhs.createdAt
                let rhsDate = sortDateForPane?(rhs) ?? rhs.createdAt
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            // Open rows, live or dormant, by the same key: starred, then newest session first.
            let rows = (openByProject[path] ?? []).map(PCodeOpenRow.pane)
                + (dormantByProject[path] ?? []).map(PCodeOpenRow.dormant)
            func rowDate(_ row: PCodeOpenRow) -> Date {
                switch row {
                case .pane(let pane): return sortDateForPane?(pane) ?? pane.createdAt
                case .dormant(let info): return info.createdDate ?? .distantPast
                }
            }
            func rowBlank(_ row: PCodeOpenRow) -> Bool {
                if case .pane(let pane) = row { return isBlankPane(pane) }
                return false
            }
            let sortedRows = rows.sorted { lhs, rhs in
                let lhsBlank = rowBlank(lhs)
                if lhsBlank != rowBlank(rhs) { return lhsBlank }
                let lhsStarred = lhs.sessionID.map(starredSessionIDs.contains) == true
                let rhsStarred = rhs.sessionID.map(starredSessionIDs.contains) == true
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = rowDate(lhs)
                let rhsDate = rowDate(rhs)
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let sortedHosted = (hostedByProject[path] ?? []).sorted { lhs, rhs in
                let lhsStarred = starredSessionIDs.contains(lhs.id)
                let rhsStarred = starredSessionIDs.contains(rhs.id)
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = lhs.updatedDate ?? .distantPast
                let rhsDate = rhs.updatedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let sortedRecent = (recentByProject[path] ?? []).sorted { lhs, rhs in
                let lhsStarred = starredSessionIDs.contains(lhs.id)
                let rhsStarred = starredSessionIDs.contains(rhs.id)
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = lhs.updatedDate ?? .distantPast
                let rhsDate = rhs.updatedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            // A hidden folder shown only for a starred session lists no others.
            let showsUnstarred = !hiddenFolders.contains(path)
                || openByProject[path] != nil || dormantByProject[path] != nil || hostedByProject[path] != nil
            var rowActivities: [String: PCodeSessionPane.Activity] = [:]
            if let activityForRow {
                for row in sortedRows.map(PCodeSidebarRow.init) { rowActivities[row.key] = activityForRow(row) }
                for hosted in sortedHosted {
                    let row = PCodeSidebarRow.hosted(hosted)
                    rowActivities[row.key] = activityForRow(row)
                }
                for recent in sortedRecent {
                    let row = PCodeSidebarRow.recent(recent)
                    rowActivities[row.key] = activityForRow(row)
                }
            }
            let resolvedDisplayName = profileName.map { lookup in
                PCodeProjectGroup.displayName(forPath: path, profileName: lookup)
            }
            return PCodeProjectGroup(
                path: path,
                displayName: resolvedDisplayName,
                openPanes: sortedOpen,
                dormantSessions: dormantByProject[path] ?? [],
                openRows: sortedRows,
                hostedSessions: sortedHosted,
                recentSessions: sortedRecent,
                remainingRecentCount: showsUnstarred ? remainingRecentCounts[path] ?? 0 : 0,
                starredSessionIDs: starredSessionIDs,
                draftPaneIDs: Set(sortedOpen.filter(isBlankPane).map(\.id)),
                rowActivities: rowActivities,
                isHidden: hiddenFolders.contains(path))
        }
    }
}
