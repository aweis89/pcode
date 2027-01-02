import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// One row of a folder's open sessions: a live pane, or a dormant session that
/// is listed as open but has no process until it is selected (lazy restore,
/// hibernation). The two sort together so hibernating a pane doesn't move it.
enum OpenRow: Identifiable {
    case pane(SessionPane)
    case dormant(SessionInfo)

    var id: String {
        switch self {
        case .pane(let pane): return "pane-\(pane.id.uuidString)"
        case .dormant(let info): return "dormant-\(info.id)"
        }
    }

    var sessionID: String? {
        switch self {
        case .pane(let pane): return pane.sessionID
        case .dormant(let info): return info.id
        }
    }

    /// A blank pane's row: a draft, not yet a session (`BlankPane`).
    var isDraft: Bool {
        if case .pane(let pane) = self { return pane.isBlank }
        return false
    }
}

/// What a folder's "Hide Folder" item does (`ProjectGroup.hideState`).
enum FolderHideState: Equatable {
    /// Hiding drops the folder now (or trims it to its starred sessions).
    case available
    /// Live panes (blank ones too) or running hosts would keep it listed: the item
    /// shows, disabled, with the count.
    case blocked(liveCount: Int)
    /// Already hidden, listed only for starred sessions: nothing left to hide.
    case hidden

    /// The menu title, which carries the reason when hiding is blocked.
    var menuTitle: String {
        guard case .blocked(let count) = self else { return "Hide Folder" }
        return "Hide Folder (\(count) session\(count == 1 ? "" : "s") still open)"
    }
}

/// One folder group in the sidebar: starred sessions float to the top, followed by open panes, detached hosts, and recent saved sessions.
struct ProjectGroup: Identifiable {
    let path: String
    /// Optional pre-resolved display name (e.g. `"Conductor (Work)"`); `name` falls back
    /// to `Self.displayName(forPath: path)` when nil or empty.
    let displayName: String?
    let openPanes: [SessionPane]
    /// Sessions listed as open with no process yet (`OpenRow.dormant`).
    let dormantSessions: [SessionInfo]
    /// `openPanes` and `dormantSessions`, in display order.
    let openRows: [OpenRow]
    let hostedSessions: [HostedSession]
    let recentSessions: [SessionInfo]
    /// Recent saved sessions in the folder beyond `recentSessions` ("Show more…").
    let remainingRecentCount: Int
    let starredSessionIDs: Set<String>
    let draftPaneIDs: Set<UUID>
    /// Resolved sidebar activity per row key (`SidebarRow.key`), combining live
    /// state, disk state, and error acknowledgments.
    let rowActivities: [String: SessionPane.Activity]
    /// The user hid the folder; it is listed only for what keeps it (`ProjectGroupBuilder`).
    let isHidden: Bool

    init(
        path: String,
        displayName: String? = nil,
        openPanes: [SessionPane],
        dormantSessions: [SessionInfo] = [],
        openRows: [OpenRow]? = nil,
        hostedSessions: [HostedSession] = [],
        recentSessions: [SessionInfo],
        remainingRecentCount: Int = 0,
        starredSessionIDs: Set<String> = [],
        draftPaneIDs: Set<UUID>? = nil,
        rowActivities: [String: SessionPane.Activity] = [:],
        isHidden: Bool = false
    ) {
        self.path = path
        self.displayName = displayName
        self.openPanes = openPanes
        self.dormantSessions = dormantSessions
        self.openRows = openRows ?? (openPanes.map(OpenRow.pane) + dormantSessions.map(OpenRow.dormant))
        self.hostedSessions = hostedSessions
        self.recentSessions = recentSessions
        self.remainingRecentCount = remainingRecentCount
        self.starredSessionIDs = starredSessionIDs
        self.draftPaneIDs = draftPaneIDs ?? Set(openPanes.filter(\.isBlank).map(\.id))
        self.rowActivities = rowActivities
        self.isHidden = isHidden
    }

    /// Every recent saved session in the folder, shown or not.
    var recentCount: Int { recentSessions.count + remainingRecentCount }

    var id: String { path }

    /// Every profile's name, for `displayName(forPath:profileName:)`. Empty off the main thread.
    static func currentProfileNames() -> [UUID: String] {
        guard Thread.isMainThread else { return [:] }
        return MainActor.assumeIsolated {
            Dictionary(uniqueKeysWithValues: ProfileStore.shared.profiles.map { ($0.id, $0.name) })
        }
    }

    /// Centralized display name for a project path: Conductor profile workspaces resolve to
    /// `"Conductor (<profile>)"` or `"Conductor"` (never a raw UUID), home resolves to `"~"`,
    /// and regular directories use their last path component.
    static func displayName(
        forPath path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String {
        if let conductorName = Conductor.displayName(
            forWorkspace: path,
            environment: environment,
            profileName: profileName
        ) {
            return conductorName
        }
        let normalized = Paths.normalize(path)
        if normalized == Paths.normalize(NSHomeDirectory()) { return "~" }
        let last = (normalized as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    var name: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return Self.displayName(forPath: path)
    }

    var abbreviatedPath: String { Paths.abbreviate(path) }

    /// When something last happened in one of its listed sessions.
    var lastActive: Date {
        let panes = openPanes.map { $0.lastResponseDate ?? $0.createdAt }
        let sessions = recentSessions.compactMap(\.updatedDate) + hostedSessions.compactMap(\.updatedDate)
        return (panes + sessions).max() ?? .distantPast
    }

    var starredOpenPanes: [SessionPane] {
        openPanes.filter { pane in pane.sessionID.map(starredSessionIDs.contains) == true }
    }

    var unstarredOpenPanes: [SessionPane] {
        openPanes.filter { pane in pane.sessionID.map(starredSessionIDs.contains) != true }
    }

    private func isDraftRow(_ row: OpenRow) -> Bool {
        if case .pane(let pane) = row { return draftPaneIDs.contains(pane.id) }
        return false
    }

    var starredOpenRows: [OpenRow] {
        openRows.filter { !isDraftRow($0) && $0.sessionID.map(starredSessionIDs.contains) == true }
    }

    var unstarredOpenRows: [OpenRow] {
        openRows.filter { !isDraftRow($0) && $0.sessionID.map(starredSessionIDs.contains) != true }
    }

    /// Blank panes' rows, listed first in the folder.
    var draftOpenRows: [OpenRow] {
        openRows.filter(isDraftRow)
    }

    var starredHostedSessions: [HostedSession] {
        hostedSessions.filter { starredSessionIDs.contains($0.id) }
    }

    var unstarredHostedSessions: [HostedSession] {
        hostedSessions.filter { !starredSessionIDs.contains($0.id) }
    }

    var starredRecentSessions: [SessionInfo] {
        recentSessions.filter { starredSessionIDs.contains($0.id) }
    }

    var unstarredRecentSessions: [SessionInfo] {
        recentSessions.filter { !starredSessionIDs.contains($0.id) }
    }

    /// What "Hide Folder" can do. Live panes and running hosts keep a folder listed, so
    /// they block it (and say so). Dormant rows don't: hiding closes them
    /// (`removeFolder`). Starred sessions don't either: a hidden folder still lists
    /// those, and only those. Opening or creating a session in a hidden folder un-hides it.
    var hideState: FolderHideState {
        let live = openPanes.count + hostedSessions.count
        if live > 0 { return .blocked(liveCount: live) }
        return isHidden && dormantSessions.isEmpty ? .hidden : .available
    }

    private func resolvedActivity(for row: SidebarRow) -> SessionPane.Activity {
        if let resolved = rowActivities[row.key] { return resolved }
        switch row {
        case .pane(let pane): return pane.activity
        case .hosted(let hosted): return hosted.activity
        case .dormant(let info), .recent(let info):
            return SidebarStatus.diskActivity(status: info.status, isHostWorking: false, isLockHeld: false)
        }
    }

    struct ActivityCounts {
        var waiting = 0
        var failed = 0
        var running = 0

        func description(unread: Int, collapsed: Bool) -> String {
            var parts = [collapsed ? "Collapsed" : "Expanded"]
            if waiting > 0 { parts.append("\(waiting) waiting for input") }
            if failed > 0 { parts.append("\(failed) failed or incomplete") }
            if unread > 0 { parts.append(Unread.countDescription(unread)) }
            if running > 0 { parts.append("\(running) running") }
            return parts.joined(separator: ", ")
        }
    }

    var activityCounts: ActivityCounts {
        var counts = ActivityCounts()
        func count(_ row: SidebarRow) {
            switch resolvedActivity(for: row) {
            case .waiting: counts.waiting += 1
            case .failed: counts.failed += 1
            case .running: counts.running += 1
            case .idle:
                // Its turn is over, but a command it waits on isn't.
                switch row {
                case .pane(let pane) where (pane.hostStatus?.runningCommands ?? 0) > 0: counts.running += 1
                case .hosted(let hosted) where hosted.host.runningCommands > 0: counts.running += 1
                default: break
                }
            }
        }
        for row in openRows { count(SidebarRow(row)) }
        for hosted in hostedSessions { count(.hosted(hosted)) }
        for recent in recentSessions { count(.recent(recent)) }
        return counts
    }

    var hasRunning: Bool { activityCounts.running > 0 }
    var hasWaiting: Bool { activityCounts.waiting > 0 }
    var hasFailed: Bool { activityCounts.failed > 0 }

    /// Whether the folder currently has at least one open, dormant, or detached live-hosted session.
    var isActive: Bool {
        !openRows.isEmpty || !hostedSessions.isEmpty
    }

    /// Hide only quiet history. A saved reply or blocker can need attention without a live host.
    func hasWorkspaceContent(unseen: Set<String>, needsReview: (String) -> Bool) -> Bool {
        isActive || recentSessions.contains { info in
            starredSessionIDs.contains(info.id) || unseen.contains(info.id)
                || resolvedActivity(for: .recent(info)) != .idle || needsReview(info.id)
        }
    }

    /// Aggregate activity across all rows in the folder.
    var activity: SessionPane.Activity? {
        let counts = activityCounts
        if counts.waiting > 0 { return .waiting }
        if counts.running > 0 { return .running }
        if counts.failed > 0 { return .failed }
        if isActive { return .idle }
        return nil
    }

    /// Every session row in the folder, in the order the sidebar draws them: starred
    /// first, then open, hosted and recent.
    var visualRows: [SidebarRow] {
        draftOpenRows.map(SidebarRow.init)
            + starredOpenRows.map(SidebarRow.init)
            + starredHostedSessions.map(SidebarRow.hosted)
            + starredRecentSessions.map(SidebarRow.recent)
            + unstarredOpenRows.map(SidebarRow.init)
            + unstarredHostedSessions.map(SidebarRow.hosted)
            + unstarredRecentSessions.map(SidebarRow.recent)
    }

    /// Whether `row` has a response not yet read: a pane keeps its own flag (it may
    /// have no session ID yet), the rest go by the workspace's persisted IDs.
    static func isUnread(_ row: SidebarRow, unseenIDs: Set<String>) -> Bool {
        switch row {
        case .pane(let pane): return pane.unseen
        case .dormant(let info), .recent(let info): return unseenIDs.contains(info.id)
        case .hosted(let hosted): return unseenIDs.contains(hosted.id)
        }
    }

    /// How many sessions in the folder, open, hosted, or saved, have an unread response.
    func unreadCount(_ unseenIDs: Set<String>) -> Int {
        var count = 0
        for row in openRows {
            switch row {
            case .pane(let pane): if pane.unseen { count += 1 }
            case .dormant(let info): if unseenIDs.contains(info.id) { count += 1 }
            }
        }
        if !unseenIDs.isEmpty {
            for hosted in hostedSessions where unseenIDs.contains(hosted.id) { count += 1 }
            for recent in recentSessions where unseenIDs.contains(recent.id) { count += 1 }
        }
        return count
    }
}

/// One candidate project/directory in the unified Command Center / launcher.
struct DirectoryCandidate: Identifiable, Hashable {
    let path: String
    let name: String
    let abbreviatedPath: String
    let openCount: Int
    let recentCount: Int
    let isCurrent: Bool
    let isPinned: Bool
    let isRawPath: Bool
    /// A folder that doesn't exist yet: choosing it creates the project.
    var isNew = false

    var id: String { isNew ? "new:\(path)" : isRawPath ? "raw:\(path)" : path }
}
