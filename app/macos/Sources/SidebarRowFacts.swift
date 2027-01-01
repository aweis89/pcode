import Foundation

/// What is known about every session, as values read at one moment: enough to give any
/// sidebar row its status, title and dates without a workspace.
struct SidebarRowFacts {
    var panes: [SessionPane] = []
    var historyByID: [String: SessionInfo] = [:]
    var hosts: [String: HostStatus] = [:]
    var lockedRunningIDs: Set<String> = []
    var acknowledgedFailures: [String: String] = [:]
    var attention: [String: SessionAttention] = [:]
    var unseenIDs: Set<String> = []
    var reviewItems: [String: ReviewItem] = [:]
    var trackedWork = TrackedWorkIndex()
    var activityTracker = SidebarActivityTracker()
    var doneMarks: [String: DoneMark] = [:]
    var doneAfterDays = SessionDone.defaultQuietDays
    var asking: Set<String> = []
    var unfinished: [String: String] = [:]
    /// What the Board knew before launch, for sessions it hasn't checked since.
    var savedBoardWork: [String: String] = [:]
    var dismissedWarnings: [String: String] = [:]
    var savedForks = SavedForks()
    var starredIDs: Set<String> = []

    func info(for pane: SessionPane) -> SessionInfo? {
        pane.sessionID.flatMap { historyByID[$0] }
    }

    /// Disk-derived + live-overlaid status for any sidebar row.
    func statusResolution(for row: SidebarRow) -> SidebarStatus.Resolution {
        switch row {
        case .pane(let pane):
            let saved = info(for: pane)
            let host = pane.hostStatus ?? pane.sessionID.flatMap { hosts[$0] }
            let liveActivity = pane.activity
            let ack = pane.sessionID.flatMap { acknowledgedFailures[$0] }
            let isLocked = pane.sessionID.map(lockedRunningIDs.contains) ?? false
            return SidebarStatus.resolve(
                paneActivity: liveActivity,
                paneFailureReason: pane.liveFailureReason,
                host: host,
                info: saved,
                isLockHeld: isLocked,
                acknowledgedToken: ack,
                paneErrorDismissed: pane.paneErrorDismissed,
                attention: pane.sessionID.flatMap { attention[$0] })
        case .dormant(let info):
            let latest = historyByID[info.id] ?? info
            return SidebarStatus.resolve(
                host: hosts[info.id],
                info: latest,
                isLockHeld: lockedRunningIDs.contains(info.id),
                acknowledgedToken: acknowledgedFailures[info.id],
                attention: attention[info.id])
        case .hosted(let hosted):
            let latest = historyByID[hosted.id] ?? hosted.info
            return SidebarStatus.resolve(
                host: hosted.host,
                info: latest,
                isLockHeld: lockedRunningIDs.contains(hosted.id),
                acknowledgedToken: acknowledgedFailures[hosted.id],
                attention: attention[hosted.id])
        case .recent(let info):
            let latest = historyByID[info.id] ?? info
            return SidebarStatus.resolve(
                host: hosts[info.id],
                info: latest,
                isLockHeld: lockedRunningIDs.contains(info.id),
                acknowledgedToken: acknowledgedFailures[info.id],
                attention: attention[info.id])
        }
    }

    func activity(for row: SidebarRow) -> SessionPane.Activity {
        statusResolution(for: row).activity
    }

    /// The session's commands still running, whatever its turn is doing.
    func runningCommands(for row: SidebarRow) -> Int {
        switch row {
        case .pane(let pane):
            return (pane.hostStatus ?? pane.sessionID.flatMap { hosts[$0] })?.runningCommands ?? 0
        case .dormant(let info), .recent(let info): return hosts[info.id]?.runningCommands ?? 0
        case .hosted(let hosted): return hosted.host.runningCommands
        }
    }

    func isUnread(_ row: SidebarRow) -> Bool {
        ProjectGroup.isUnread(row, unseenIDs: unseenIDs)
    }

    /// Parent session ID for a sidebar row, when it was forked from another session.
    func forkedFrom(for row: SidebarRow) -> String? {
        switch row {
        case .pane(let pane):
            return pane.forkedFrom ?? info(for: pane)?.forkedFrom ?? pane.hostStatus?.forkedFrom
        case .dormant(let info), .recent(let info):
            return info.forkedFrom
        case .hosted(let hosted):
            return hosted.info.forkedFrom ?? hosted.host.forkedFrom
        }
    }

    /// Parent session ID for a session that may have no row.
    func forkedFrom(sessionID: String) -> String? {
        panes.first(where: { $0.sessionID == sessionID })?.forkedFrom
            ?? historyByID[sessionID]?.forkedFrom
            ?? hosts[sessionID]?.forkedFrom
    }

    private static func normalizeTitle(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Resolve the best display title for an open pane, preferring live terminal
    /// titles (e.g. after `/rename` or auto-titling) while falling back to the
    /// saved `session.json` label when the terminal still has Ghostty's placeholder
    /// or an OSC 0 120-char truncation prefix of a longer saved label.
    static func displayTitle(paneTitle: String, savedLabel: String?) -> String {
        let normalizedLive = normalizeTitle(paneTitle)
        let isPlaceholder = normalizedLive.isEmpty || normalizedLive == "👻"
        let normalizedSaved = savedLabel.map(normalizeTitle)
        let validSaved = (normalizedSaved?.isEmpty == false) ? normalizedSaved : nil

        if !isPlaceholder {
            // `TabTitle` truncates OSC 0 to 120 Python chars (Unicode scalars); keep the
            // full saved label only when the live title actually hit that 120-char boundary,
            // so `/rename` to a shorter prefix still takes effect immediately.
            if let validSaved,
               validSaved.unicodeScalars.count > 120,
               normalizedLive.unicodeScalars.count >= 120,
               validSaved.hasPrefix(normalizedLive) {
                return validSaved
            }
            return normalizedLive
        }
        return validSaved ?? SessionInfo.newSessionLabel
    }

    /// Display title for any sidebar row (used for fork tooltips and Fork sheet headers).
    func displayTitle(for row: SidebarRow) -> String {
        switch row {
        case .pane(let pane):
            return Self.displayTitle(
                paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info(for: pane)))
        case .dormant(let info):
            return Self.displayTitle(paneTitle: hosts[info.id]?.title ?? "", savedLabel: info.label)
        case .hosted(let hosted):
            return hosted.title
        case .recent(let info):
            return info.label
        }
    }

    // MARK: Dates

    /// When `row`'s latest response finished, as its subtitle shows it.
    func responseDate(for row: SidebarRow) -> Date? {
        switch row {
        case .pane(let pane): return pane.lastResponseDate(saved: info(for: pane))
        case .dormant(let info), .recent(let info): return info.updatedDate
        case .hosted(let hosted): return hosted.updatedDate
        }
    }

    /// When `row`'s session was created (fixed order in Pinned).
    func createdDate(for row: SidebarRow) -> Date? {
        switch row {
        case .pane(let pane): return pane.sortDate(saved: info(for: pane))
        case .dormant(let info), .recent(let info): return info.createdDate
        case .hosted(let hosted): return hosted.info.createdDate
        }
    }

    /// Most recent activity or creation date for `row` (newest-first order in Inactive).
    func recencyDate(for row: SidebarRow) -> Date? {
        switch row {
        case .pane(let pane):
            let saved = info(for: pane)
            return pane.lastResponseDate(saved: saved) ?? pane.sortDate(saved: saved)
        case .dormant(let info), .recent(let info):
            return info.updatedDate ?? info.createdDate
        case .hosted(let hosted):
            return hosted.updatedDate ?? hosted.info.createdDate
        }
    }

    /// Recent follows turn boundaries, not when the workspace first noticed a running host.
    /// `host.py` touches `updated` on turn start/finish, not streaming, attach or approval
    /// updates. Keep the start fixed through mid-turn manifest writes (e.g. compaction).
    static func recentActivityDate(
        host: HostStatus?, updated: Date?, completed: Date?, created: Date?
    ) -> Date? {
        var finished: Date?
        if let host, host.updated > 0 {
            let boundary = Date(timeIntervalSince1970: host.updated)
            if host.isWorking { return boundary }
            if host.state == "idle" { finished = boundary }
        }
        return [updated, completed, finished].compactMap { $0 }.max() ?? created
    }

    func recentActivityDate(for row: SidebarRow) -> Date? {
        switch row {
        case .pane(let pane):
            guard let id = pane.sessionID else { return pane.sortDate(saved: nil) }
            let saved = historyByID[id]
            let host = pane.hostStatus?.sessionID == id ? pane.hostStatus : hosts[id]
            return Self.recentActivityDate(
                host: host, updated: saved?.updatedDate,
                completed: pane.lastResponseDate, created: pane.sortDate(saved: saved))
        case .dormant(let info), .recent(let info):
            let saved = historyByID[info.id] ?? info
            return Self.recentActivityDate(
                host: hosts[info.id], updated: saved.updatedDate, completed: nil, created: saved.createdDate)
        case .hosted(let hosted):
            return Self.recentActivityDate(
                host: hosted.host, updated: hosted.info.updatedDate, completed: nil, created: hosted.info.createdDate)
        }
    }

    // MARK: Work

    /// The session's work needs the user, and they haven't dismissed that, on its own or by
    /// marking the session done. Done marks alone don't say so: To Do starts with some.
    func workNeedsAction(_ id: String) -> Bool {
        guard let work = reviewItems[id]?.snapshot, work.status.needsAction else { return false }
        return dismissedWarnings[id] != work.warningToken
    }

    /// The status of the session's work for sorting, or nil once the user dealt with it.
    func workStatus(for row: SidebarRow) -> WorkSnapshot.Status? {
        guard let id = row.sessionID, let status = reviewItems[id]?.snapshot.status else { return nil }
        return status.needsAction && !workNeedsAction(id) ? nil : status
    }

    /// Whether `row` waits on the user: a question, a failure, or work to review.
    func needsUser(_ row: SidebarRow) -> Bool {
        switch activity(for: row) {
        case .waiting, .failed: return true
        case .running: return false
        case .idle: return workStatus(for: row)?.needsAction == true
        }
    }

    /// Only clear replies whose change is verified, never a draft or a live request.
    func canMarkCompletedRead(_ row: SidebarRow) -> Bool {
        guard let id = row.sessionID, let item = reviewItems[id], item.snapshot.isDeliveredChange,
              trackedWork.loadedProjects.contains(item.project),
              trackedWork.bySession[id]?.contains(where: { $0.status != .done }) != true,
              isUnread(row), !starredIDs.contains(id), activity(for: row) == .idle,
              runningCommands(for: row) == 0 else { return false }
        if case .pane(let pane) = row, pane.hasDraft { return false }
        return true
    }

    // MARK: Done

    /// Whether the To Do view counts `row` as done.
    func isDone(
        _ row: SidebarRow, activity: SessionPane.Activity, isPinned: Bool, now: Date = Date()
    ) -> Bool {
        guard let id = row.sessionID, !id.isEmpty else { return false }
        return SessionDone.isDone(
            mark: doneMarks[id], turns: historyByID[id]?.turns ?? row.sessionTurns ?? 0,
            activity: activity, runningCommands: runningCommands(for: row),
            isPinned: isPinned, needsAction: workNeedsAction(id), isHeld: hold(for: row) != nil,
            lastActivity: recentActivityDate(for: row), now: now, quietDays: doneAfterDays)
    }

    /// Why a quiet session may still need the user, which keeps it from being done by itself.
    func hold(for row: SidebarRow) -> String? {
        guard let id = row.sessionID else { return nil }
        if case .pane(let pane) = row, pane.hasDraft { return "Has an unsent message" }
        if isUnread(row) { return "You haven't read the reply" }
        return openWork(id) ?? (asking.contains(id) ? "Ended with a question" : nil)
    }

    /// Why the session's change isn't finished, or nil.
    func openWork(_ id: String) -> String? {
        if let reason = reviewItems[id] == nil ? savedBoardWork[id] : boardWork(id) { return reason }
        return isMergedOnGitHub(id) ? nil : unfinished[id]
    }

    /// A squash merge can look unmerged to Git, until it is fetched.
    func isMergedOnGitHub(_ id: String) -> Bool {
        guard let work = reviewItems[id]?.snapshot else { return false }
        return work.status == .done && work.prState == "MERGED"
    }

    /// What the Board knows of open work. Not `unverified`: that it can't tell whose changes are
    /// whose is no reason. A pull request counts until it is merged or closed, also where opening
    /// one is all the project asks for. Those aren't checked again, so after a while the last
    /// word on them says nothing.
    func boardWork(_ id: String, now: Date = Date()) -> String? {
        guard let item = reviewItems[id] else { return nil }
        let work = item.snapshot
        if work.status == .waiting || workNeedsAction(id) {
            return work.reason.isEmpty ? work.status.label : work.reason
        }
        let isRecent = now.timeIntervalSince(item.checkedAt) < 14 * 86_400
        return work.prState == "OPEN" && isRecent ? "Pull request is open" : nil
    }

    /// Whether `row` counts as done once idle: marked, or unused for the quiet period.
    func isMarkedDoneOrQuiet(_ id: String, row: SidebarRow, now: Date = Date()) -> Bool {
        let mark = doneMarks[id]
        return mark?.done == true || !SessionDone.isRecent(
            mark: mark, lastActivity: recentActivityDate(for: row), now: now, quietDays: doneAfterDays)
    }

    /// When a done `row` was marked so, or else last used.
    func doneDate(for row: SidebarRow) -> Date {
        if let id = row.sessionID, let mark = doneMarks[id], mark.done,
           (historyByID[id]?.turns ?? row.sessionTurns ?? 0) <= mark.turns { return mark.at }
        return recentActivityDate(for: row) ?? .distantPast
    }

    // MARK: Grouping

    /// `row` as `SidebarGrouping` sorts it into sections, known there by `id`.
    func candidate(
        id: Int, row: SidebarRow, in group: ProjectGroup
    ) -> SidebarGrouping.Candidate<Int> {
        let isDraft: Bool
        if case .pane(let pane) = row {
            isDraft = group.draftPaneIDs.contains(pane.id)
        } else {
            isDraft = false
        }
        return SidebarGrouping.Candidate(
            id: id,
            key: row.key,
            sessionID: row.sessionID,
            forkedFrom: forkedFrom(for: row),
            isDraft: isDraft,
            isStarred: row.sessionID.map(group.starredSessionIDs.contains) == true,
            activity: group.rowActivities[row.key] ?? activity(for: row),
            runningCommands: runningCommands(for: row),
            workStatus: workStatus(for: row),
            isUnread: isUnread(row),
            waitingSince: activityTracker.waitingSince[row.key],
            finishedAt: responseDate(for: row),
            runningSince: activityTracker.runningSince[row.key],
            recencyDate: recencyDate(for: row),
            createdDate: createdDate(for: row)
        )
    }
}
