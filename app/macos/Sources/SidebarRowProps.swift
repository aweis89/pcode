import Combine
import Foundation

/// The workspace state a sidebar session row draws, behind a protocol so the row
/// builder can be tested without a `Ghostty.App`.
@MainActor
protocol SidebarRowPropsSource: AnyObject {
    var selected: UUID? { get }
    var reviewItems: [String: ReviewItem] { get }
    func reviewOverride(sessionID: String) -> ReviewMode?
    func workNeedsAction(sessionID: String) -> Bool
    var trafficCues: [String: SessionTraffic.Cue] { get }
    func statusResolution(for row: SidebarRow) -> SidebarStatus.Resolution
    func observedSince(_ activity: SessionPane.Activity, for pane: SessionPane) -> Date?
    func isUnread(_ row: SidebarRow) -> Bool
    func isStarred(_ sessionID: String?) -> Bool
    func scheduleTitle(forSession sessionID: String?) -> String?
    func info(for pane: SessionPane) -> SessionInfo?
    func hostStatus(forSession sessionID: String) -> HostStatus?
}

extension SidebarRowPropsSource {
    var reviewItems: [String: ReviewItem] { [:] }
    func reviewOverride(sessionID: String) -> ReviewMode? { nil }
    func workNeedsAction(sessionID: String) -> Bool { true }
}

extension Workspace: SidebarRowPropsSource {
    func scheduleTitle(forSession sessionID: String?) -> String? {
        resources.taskBoard.scheduleTitle(forSession: sessionID)
    }
    func workNeedsAction(sessionID: String) -> Bool { rowFacts.workNeedsAction(sessionID) }
    var trafficCues: [String: SessionTraffic.Cue] { resources.attention.trafficCues }

    // `nonisolated`: the workspace itself is not on the main actor, and calls these too.

    /// Disk-derived + live-overlaid status for any sidebar row.
    nonisolated func statusResolution(for row: SidebarRow) -> SidebarStatus.Resolution {
        rowFacts.statusResolution(for: row)
    }

    nonisolated func observedSince(_ activity: SessionPane.Activity, for pane: SessionPane) -> Date? {
        let tracker = resources.sessionHistory.activityTracker
        let key = SidebarRow.pane(pane).key
        switch activity {
        case .running: return tracker.runningSince[key]
        case .waiting: return tracker.waitingSince[key]
        case .idle, .failed: return nil
        }
    }

    nonisolated func isUnread(_ row: SidebarRow) -> Bool {
        ProjectGroup.isUnread(row, unseenIDs: resources.readState.unseenIDs)
    }

    nonisolated func isStarred(_ sessionID: String?) -> Bool {
        resources.sessionHistory.isStarred(sessionID)
    }
}

/// Everything one sidebar session row shows, resolved by the list that owns it.
///
/// Rows used to observe the whole workspace and the Peek mirror, so every selection
/// change or Peek open/dismiss re-evaluated every mounted row. The list now builds
/// these values and the row compares them (`SidebarRowView` is `Equatable`), so
/// only rows whose values changed redraw. Anything a row or its context menu reads
/// from the workspace has to be in here, or the row goes stale.
struct SidebarRowProps: Equatable {
    /// What the row's text comes from.
    enum Content: Equatable {
        /// An open pane: `PaneRow` observes the pane and derives its title and
        /// age from it, the saved info and the age clock.
        case pane(info: SessionInfo?, now: Date)
        /// A dormant, hosted or recent session, with its text resolved here.
        case session(title: String, subtitle: String?, ageText: String?)
    }

    /// Keep polling timestamps and sheet-only details out of row equality.
    struct ReviewBadge: Equatable {
        let status: WorkSnapshot.Status
        let symbol: String
        let showsUnmerged: Bool
        let number: Int?
        let help: String

        /// Something is wrong, rather than ready to look at: a click dismisses it.
        var isWarning: Bool { status == .blocked }

        init?(_ work: WorkSnapshot, activity: SessionPane.Activity) {
            guard work.status.needsAction || (work.source == .pullRequest && work.status == .waiting)
                || (work.isDeliveredChange && activity == .idle) else {
                return nil
            }
            let source: String
            switch work.source {
            case .session:
                // No change to show for read-only turns, or for an ordinary
                // failure/question already represented by the activity mark.
                guard activity == .idle else { return nil }
                source = "Session"
            case .local: source = "Local changes"
            case .pullRequest: source = work.number > 0 ? "PR #\(work.number)" : "Pull request"
            }
            status = work.status
            // Reserve the check for Mark Done. Delivery can mean a commit or an open PR.
            // Local receipts record the merge in their reason, not in prState.
            let merged = work.source == .local
                ? work.reason.hasPrefix("Merged into ") : work.prState == "MERGED"
            showsUnmerged = status == .done && !merged
            switch status {
            case .done: symbol = showsUnmerged ? "arrow.triangle.branch" : GitHubSymbol.merge
            case .blocked: symbol = "exclamationmark.octagon.fill"
            case .waiting: symbol = "hourglass"
            case .manual: symbol = "person.crop.circle.badge.questionmark"
            case .review, .unverified: symbol = work.status.symbol
            }
            number = work.source == .pullRequest && work.number > 0 ? work.number : nil
            let label: String
            switch status {
            case .blocked: label = "Needs intervention"
            case .done where showsUnmerged: label = work.prState == "OPEN" ? "Open" : "Merge not confirmed"
            case .done: label = "Merged"
            default: label = status.label
            }
            help = ["\(source) · \(label)", work.title, work.reason]
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    struct State: Equatable {
        var sessionID: String?
        var traffic: SessionTraffic.Cue? = nil
        var review: ReviewBadge? = nil
        /// The menu still opens a review whose badge was dismissed.
        var canOpenReview = false
        var reviewOverride: ReviewMode? = nil
        var content: Content
        var folderName: String?
        /// Abbreviated project path for tooltips (carried here so `.equatable()` invalidates on change).
        var folderPath: String? = nil
        /// The full resolution: the context menu reads the failure flags too.
        var resolution: SidebarStatus.Resolution
        var unread: Bool
        var isSelected: Bool
        var isPeeked: Bool
        var isPinned: Bool
        /// Mark Done or its reverse, in the To Do view.
        var doneAction: DoneAction? = nil
        var scheduleTitle: String?
        var forkLayout: SidebarForkTree.LaidOut<String>?
        var activitySince: Date? = nil
        /// Non-nil for Status and To Do. Recent also supplies a project, but has no section.
        var flatSection: SidebarFlatSectionKind? = nil
        /// Short id drawn beside a title that can't tell the row apart (`SidebarTitleDetail`).
        var titleDetail: String? = nil
        /// Set when the session has fork relatives, wherever they are.
        var forkMark: ForkMark? = nil
    }

    /// Carried for the row's actions and menu; compared by `isSameRow`.
    let row: SidebarRow
    /// Carried for the row view; its layout is compared through `state.forkLayout`.
    let forkEntry: SidebarForkTree.Entry?
    let state: State

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && isSameRow(lhs.row, rhs.row)
    }

    /// Same kind and same data. Panes compare by identity: their live state is
    /// observed by `PaneRow`, and what the menu needs is in `State`.
    static func isSameRow(_ lhs: SidebarRow, _ rhs: SidebarRow) -> Bool {
        switch (lhs, rhs) {
        case let (.pane(a), .pane(b)): return a === b
        case let (.dormant(a), .dormant(b)), let (.recent(a), .recent(b)): return a == b
        case let (.hosted(a), .hosted(b)): return a == b
        default: return false
        }
    }

    static func subtitle(project: String?, age: String?) -> String? {
        let parts = [project, age].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Only show elapsed time with evidence of a start, never from the previous answer.
    @MainActor
    static func timing(
        activity: SessionPane.Activity, since: Date?, updated: Date?, now: Date
    ) -> String? {
        switch activity {
        case .running, .waiting:
            guard let since, since <= now, let age = TimeFormat.relative(since, now: now) else { return nil }
            let duration = age == "now" ? "<1m" : age
            return "\(duration) elapsed"
        case .idle, .failed:
            return TimeFormat.relative(updated, now: now)
        }
    }

    /// Effective `now` for rendering an open pane row's age. When the sidebar age clock's
    /// snapshot predates a newly recorded `responseDate` or `activitySince` (e.g. while paused
    /// off-screen or between 30s ticks), advance to `currentDate()` so open rows do not stay
    /// pinned at `"now"` or omit elapsed time.
    static func effectiveNow(
        clockNow: Date,
        responseDate: Date?,
        activitySince: Date? = nil,
        currentDate: () -> Date = Date.init
    ) -> Date {
        let predatesResponse = responseDate.map { clockNow < $0 } ?? false
        let predatesActivity = activitySince.map { clockNow < $0 } ?? false
        if predatesResponse || predatesActivity {
            return max(clockNow, currentDate())
        }
        return clockNow
    }

    @MainActor
    static func make(
        row: SidebarRow,
        source: SidebarRowPropsSource,
        isPeeked: (_ paneID: UUID?, _ sessionID: String?) -> Bool,
        /// The row a click chose whose session isn't shown yet (`PendingSelection`):
        /// it draws as selected in place of the selected session's row.
        pendingRowKey: String? = nil,
        now: Date,
        folderName: String? = nil,
        folderPath: String? = nil,
        forkEntry: SidebarForkTree.Entry? = nil,
        flatSection: SidebarFlatSectionKind? = nil,
        doneAction: DoneAction? = nil,
        titleDetail: String? = nil,
        forkMark: ForkMark? = nil,
        currentDate: () -> Date = Date.init
    ) -> SidebarRowProps {
        let resolution = source.statusResolution(for: row)
        let showsProject = flatSection != nil || folderName != nil
        var activitySince = showsProject && resolution.activity == .waiting
            ? resolution.attention.flatMap { TimeFormat.parseISO8601($0.createdAt) } : nil
        if showsProject, resolution.activity == .running {
            // Working hosts stamp the turn start; streaming and attach don't touch it.
            let host: HostStatus?
            switch row {
            case .hosted(let hosted): host = hosted.host
            case .pane(let pane): host = pane.hostStatus
            case .dormant(let info), .recent(let info): host = source.hostStatus(forSession: info.id)
            }
            if let host, host.sessionID == row.sessionID, host.isWorking, host.updated > 0 {
                activitySince = Date(timeIntervalSince1970: host.updated)
            }
        }
        func session(_ title: String, updated: Date?) -> Content {
            let rowNow = Self.effectiveNow(
                clockNow: now,
                responseDate: updated,
                activitySince: activitySince,
                currentDate: currentDate)
            let age = showsProject
                ? timing(activity: resolution.activity, since: activitySince, updated: updated, now: rowNow)
                : TimeFormat.relative(updated, now: rowNow)
            return .session(title: title, subtitle: subtitle(project: folderName, age: age), ageText: age)
        }
        let sessionID = row.sessionID
        let content: Content
        var paneID: UUID?
        var isSelected = false
        switch row {
        case .pane(let pane):
            if showsProject, activitySince == nil {
                activitySince = source.observedSince(resolution.activity, for: pane)
            }
            paneID = pane.id
            isSelected = pane.id == source.selected
            content = .pane(info: source.info(for: pane), now: now)
        case .dormant(let info):
            let host = source.hostStatus(forSession: info.id)
            content = session(
                SidebarRowFacts.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label),
                updated: info.updatedDate)
        case .hosted(let hosted):
            content = session(hosted.title, updated: showsProject ? hosted.info.updatedDate : hosted.updatedDate)
        case .recent(let info):
            content = session(info.label, updated: info.updatedDate)
        }
        if let pendingRowKey { isSelected = row.key == pendingRowKey }
        let review = sessionID.flatMap { source.reviewItems[$0] }.flatMap {
            ReviewBadge($0.snapshot, activity: resolution.activity)
        }
        let showsReview = review.map { badge in
            !badge.status.needsAction || sessionID.map(source.workNeedsAction(sessionID:)) == true
        } ?? false
        let state = State(
            sessionID: sessionID,
            traffic: sessionID.flatMap { source.trafficCues[$0] },
            review: showsReview ? review : nil,
            canOpenReview: review != nil,
            reviewOverride: sessionID.flatMap { source.reviewOverride(sessionID: $0) },
            content: content,
            folderName: folderName,
            folderPath: folderPath,
            resolution: resolution,
            unread: source.isUnread(row),
            isSelected: isSelected,
            isPeeked: isPeeked(paneID, sessionID),
            isPinned: source.isStarred(sessionID),
            doneAction: doneAction,
            scheduleTitle: source.scheduleTitle(forSession: sessionID),
            forkLayout: forkEntry.map(forkLayout(of:)),
            activitySince: activitySince,
            flatSection: flatSection,
            titleDetail: titleDetail,
            forkMark: forkMark)
        return SidebarRowProps(row: row, forkEntry: forkEntry, state: state)
    }

    /// The entry's tree layout without its row, so it can be compared.
    static func forkLayout(of entry: SidebarForkTree.Entry) -> SidebarForkTree.LaidOut<String> {
        SidebarForkTree.LaidOut(
            id: entry.row.id,
            depth: entry.depth,
            isFork: entry.isFork,
            isFirstSibling: entry.isFirstSibling,
            isLastSibling: entry.isLastSibling,
            ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
            directChildCount: entry.directChildCount,
            totalDescendantCount: entry.totalDescendantCount,
            isCollapsed: entry.isCollapsed,
            collapseControl: entry.collapseControl,
            parentTitle: entry.parentTitle)
    }
}

/// A short session id drawn beside a row's title when the title alone can't tell the
/// row apart: a placeholder title (`SessionInfo.isPlaceholderTitle`), or a title
/// another row of the same project shares.
/// Rows with unique titles get nothing, so the common case stays uncluttered.
enum SidebarTitleDetail {
    /// The same prefix the task board shows for a session (`TaskSourceLabel`).
    static func shortID(_ sessionID: String) -> String { String(sessionID.prefix(8)) }

    private struct Key: Hashable { let project: String; let title: String }

    /// Session id -> detail for each listed row that needs one. A session listed twice
    /// (a duplicated fork row) doesn't collide with itself.
    static func details<Row>(
        _ rows: [Row],
        sessionID: (Row) -> String?,
        title: (Row) -> String,
        project: (Row) -> String
    ) -> [String: String] {
        var sessions: [Key: Set<String>] = [:]
        for row in rows {
            guard let id = sessionID(row), !id.isEmpty else { continue }
            sessions[Key(project: project(row), title: title(row)), default: []].insert(id)
        }
        var details: [String: String] = [:]
        for (key, ids) in sessions where SessionInfo.isPlaceholderTitle(key.title) || ids.count > 1 {
            for id in ids { details[id] = shortID(id) }
        }
        return details
    }

    /// `details` for sidebar rows, titled as the rows draw them.
    @MainActor
    static func details<Row>(
        _ rows: [Row], workspace: Workspace, row: (Row) -> SidebarRow, project: (Row) -> String
    ) -> [String: String] {
        let facts = workspace.rowFacts
        return details(
            rows,
            sessionID: { row($0).sessionID },
            title: { facts.displayTitle(for: row($0)) },
            project: project)
    }
}

/// Fires when any open pane's title changes, so the sidebar lists that build
/// `SidebarTitleDetail` re-resolve it. Pane titles (auto-title, `/rename`) don't
/// publish on the workspace, and observing each whole pane would redraw the lists on
/// every streamed token; this carries only title changes.
final class PaneTitleSignal: ObservableObject {
    @Published private(set) var revision = 0
    private var subscriptions: [UUID: AnyCancellable] = [:]

    func observe(panes: [SessionPane]) {
        observe(panes.map { (id: $0.id, title: $0.$title.eraseToAnyPublisher()) })
    }

    /// Keeps the subscription of a pane already observed; drops panes that are gone.
    func observe(_ titles: [(id: UUID, title: AnyPublisher<String, Never>)]) {
        var next: [UUID: AnyCancellable] = [:]
        next.reserveCapacity(titles.count)
        for (id, title) in titles {
            if let existing = subscriptions.removeValue(forKey: id) {
                next[id] = existing
                continue
            }
            // `@Published` replays the current title on subscribe: only changes count.
            next[id] = title.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.bumpOnMain() }
        }
        subscriptions = next
    }

    private func bumpOnMain() {
        if Thread.isMainThread {
            revision &+= 1
        } else {
            DispatchQueue.main.async { [weak self] in self?.revision &+= 1 }
        }
    }
}
