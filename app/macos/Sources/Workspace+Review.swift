import AppKit
import Combine
import Foundation

struct ReviewError: LocalizedError, Decodable {
    let error: String
    var errorDescription: String? { error }
    static let changed = Self(error: "The session or its delivery policy changed.")
}

/// One JSON line per session. The host command is launched in the project's own
/// environment, just like the Board probe (including project-specific gh auth).
struct WorkClient: Sendable {
    let project: String
    let policy: CompletionPolicy

    private func run<T: Decodable & Sendable>(
        _ action: String, _ args: [String], as type: T.Type
    ) async throws -> [T] {
        try await Task.detached(priority: action == "probe" ? .utility : .userInitiated) {
            guard FolderTrust.shared.isTrusted(project) else {
                throw ReviewError(error: "Trust this project before inspecting its work.")
            }
            let data = try JSONEncoder().encode(policy)
            let command = ["--session-work", project, String(decoding: data, as: UTF8.self), action] + args
            let result = NativeCommands.runPcode(command, directory: project, timeout: 55)
            let decoder = JSONDecoder()
            var rows: [T] = []
            var failure: ReviewError?
            for line in result.output.split(separator: "\n") {
                let data = Data(line.utf8)
                if let value = try? decoder.decode(type, from: data) {
                    rows.append(value)
                } else if let error = try? decoder.decode(ReviewError.self, from: data) {
                    failure = error
                }
            }
            guard result.status == 0, !rows.isEmpty else {
                throw failure ?? ReviewError(error: "Pcode could not verify this work. Check the project and try again.")
            }
            return rows
        }.value
    }

    func probe(_ ids: [String]) async throws -> [WorkSnapshot] {
        try await run("probe", ids, as: WorkSnapshot.self)
    }

    func detail(_ item: ReviewItem, since: String?) async throws -> ReviewDetail {
        let receipt = item.snapshot.status == .done
        let args = [item.id, receipt ? item.snapshot.head : item.snapshot.revision] + (since.map { [$0] } ?? [])
        return try await run(receipt ? "receipt" : "detail", args, as: ReviewDetail.self)[0]
    }

    func finish(_ item: ReviewItem) async throws -> WorkSnapshot {
        var args = [item.id, item.snapshot.revision]
        if let viewer = item.snapshot.viewer, !viewer.isEmpty { args.append(viewer) }
        return try await run("finish", args, as: WorkSnapshot.self)[0]
    }
}

/// Bounded, app-local scheduling only. Verified outcomes live in the existing
/// Board decisions, not in a second issue database. No polling per row or view.
final class WorkMonitor {
    private var subscriptions = Set<AnyCancellable>()
    var projects: Set<String> = []
    var processing: Set<String> = []
    var checked: [String: Date] = [:]
    var policies: [String: CompletionPolicy] = [:]
    var generation: [String: UInt64] = [:]
    var lastProjectCheck: [String: Date] = [:]
    var nextProjectCheck: [String: Date] = [:]
    /// Seconds until a session whose last check found nothing new is checked again.
    private var intervals: [String: TimeInterval] = [:]
    static let checkInterval: TimeInterval = 60
    static let slowestCheckInterval: TimeInterval = 300

    func start(_ workspace: Workspace) {
        // Keep the background Inbox live. Only a due project (including a skipped
        // batch or failed probe) needs a board rebuild on the retry tick.
        workspace.resources.taskBoard.$tasksByProject.map(\.isEmpty).removeDuplicates()
            .map { empty -> AnyPublisher<Date, Never> in
                if empty { return Empty().eraseToAnyPublisher() }
                return Timer.publish(every: 15, tolerance: 2, on: .main, in: .common)
                    .autoconnect().eraseToAnyPublisher()
            }.switchToLatest()
            .sink { [weak workspace] now in workspace?.refreshSessionWork(dueBy: now) }
            .store(in: &subscriptions)
        workspace.resources.taskBoard.$tasksByProject
            .combineLatest(workspace.resources.taskBoard.$trackedWorkIndex,
                           HostWatcher.shared.$statuses.map { $0.mapValues(\.state) }.removeDuplicates())
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak workspace] _ in workspace?.refreshSessionWork() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak workspace] _ in workspace?.refreshSessionWork() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self, weak workspace] _ in
                self?.resetIntervals()
                workspace?.refreshSessionWork()
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .pcodeCompletionPolicyChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak workspace] note in
                if let project = note.object as? String { workspace?.refreshBoardCompletion(project: project) }
            }.store(in: &subscriptions)
    }

    func settled(_ id: String, in workspace: Workspace) {
        guard !subscriptions.isEmpty else { return }
        // Let the host flush its final records before probing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak workspace] in
            guard let workspace, let project = workspace.reviewProject(id) else { return }
            workspace.workMonitor.generation[id, default: 0] &+= 1
            workspace.workMonitor.forget(id)
            workspace.refreshBoardCompletion(project: project)
        }
    }

    func retryDate(_ id: String) -> Date {
        guard let last = checked[id] else { return .distantPast }
        return last.addingTimeInterval(intervals[id] ?? Self.checkInterval)
    }

    /// Each check runs dozens of git commands, and a settled session usually has the
    /// same answer every time, so repeats back off. A new turn or policy is checked at
    /// once whatever the interval, and a review or anything that depends on a remote
    /// (a pull request, or a policy that needs a push or CI) keeps minute checks.
    func noteCheck(_ snapshot: WorkSnapshot, previous: WorkSnapshot?, updated: Date? = nil,
                   policy: CompletionPolicy = CompletionPolicy(), at date: Date) {
        let id = snapshot.sessionID
        defer { checked[id] = date }
        guard let last = checked[id], (updated ?? .distantPast) <= last else {
            intervals.removeValue(forKey: id)
            return
        }
        let remote = snapshot.source == .pullRequest || policy.requirement == .pushed
            || policy.requirePush || policy.requireCI
        if snapshot.status == .manual, previous == nil {
            // No delivery evidence, common for ordinary chat: the host has flushed by now.
            intervals[id] = Self.slowestCheckInterval
        } else if snapshot.status == .unverified || snapshot.status == .blocked,
                  !remote,
                  previous?.status == snapshot.status, previous?.reason == snapshot.reason {
            intervals[id] = min((intervals[id] ?? Self.checkInterval) * 2, Self.slowestCheckInterval)
        } else {
            intervals.removeValue(forKey: id)
        }
    }

    /// The reader may have committed or merged elsewhere while the app was in the background.
    func resetIntervals() { intervals.removeAll() }

    func forget(_ id: String) {
        checked.removeValue(forKey: id)
        intervals.removeValue(forKey: id)
    }

    func due(_ session: BoardSessionSnapshot, now: Date, changed: Bool) -> Bool {
        guard !session.sessionID.isEmpty, !processing.contains(session.sessionID) else { return false }
        guard !changed, let last = checked[session.sessionID] else { return true }
        return last < (session.updatedDate ?? .distantPast) || now >= retryDate(session.sessionID)
    }
}

extension Workspace {
    var reviewQueue: [ReviewItem] {
        reviewItems.values.filter { $0.snapshot.status.needsAction }.sorted {
            if $0.snapshot.status != $1.snapshot.status { return $0.snapshot.status == .blocked }
            if $0.checkedAt != $1.checkedAt { return $0.checkedAt < $1.checkedAt }
            return $0.id < $1.id
        }
    }

    func showReview(sessionID: String) {
        guard reviewItems[sessionID] != nil else { return }
        reviewTarget = ReviewTarget(id: sessionID)
    }

    fileprivate func reviewProject(_ id: String) -> String? {
        if let pane = panes.first(where: { $0.sessionID == id }) { return projectPath(for: pane) }
        return resources.sessionHistory.historyByID[id]?.normalizedProjectPath ?? reviewItems[id]?.project
    }

    func reviewOverride(sessionID: String) -> ReviewMode? {
        for policy in workMonitor.policies.values {
            if let mode = policy.overrides?[sessionID] { return mode }
        }
        return nil
    }

    func setReviewOverride(_ mode: ReviewMode?, sessionID: String) {
        guard let project = reviewProject(sessionID), !project.isEmpty else { return }
        var policy = CompletionPolicy.load(project: project)
        var overrides = policy.overrides ?? [:]
        overrides[sessionID] = mode
        policy.overrides = overrides.isEmpty ? nil : overrides
        do {
            try policy.save(project: project)
            forgetWork(sessionID)
            refreshBoardCompletion(project: project)
        } catch { selectedPane?.composer.showToast("Could not save the review policy: \(error.localizedDescription)") }
    }

    func forgetWork(_ sid: String) {
        guard !sid.isEmpty else { return }
        workMonitor.generation[sid, default: 0] &+= 1
        workMonitor.forget(sid)
        if reviewItems[sid] != nil { reviewItems.removeValue(forKey: sid) }
    }

    func refreshSessionWork(dueBy now: Date? = nil) {
        let projects = Set(resources.taskBoard.tasksByProject.keys)
        workMonitor.nextProjectCheck = workMonitor.nextProjectCheck.filter { projects.contains($0.key) }
        for item in reviewItems.values where !projects.contains(item.project) { forgetWork(item.id) }
        let oldest = projects.filter { project in
            guard let now else { return true }
            return (workMonitor.nextProjectCheck[project] ?? .distantPast) <= now
        }.sorted {
            (workMonitor.lastProjectCheck[$0] ?? .distantPast) < (workMonitor.lastProjectCheck[$1] ?? .distantPast)
        }
        for project in oldest {
            refreshBoardCompletion(project: project)
        }
    }

    /// Refresh only settled sessions, prioritizing new turns. A manually reopened
    /// card is intentionally pinned and never closed by a background probe.
    func refreshBoardCompletion(project: String) {
        let monitor = workMonitor
        monitor.nextProjectCheck.removeValue(forKey: project)
        guard !project.isEmpty, resources.taskBoard.tasksByProject[project] != nil, !monitor.projects.contains(project),
              monitor.projects.count < 2 else { return }
        let now = Date()
        monitor.lastProjectCheck[project] = now
        let policy = CompletionPolicy.load(project: project)
        let priorPolicy = monitor.policies[project]
        let changed = priorPolicy != policy
        func monitorPolicyChanged(_ id: String) -> Bool {
            guard changed, let previous = priorPolicy else { return false }
            return previous.effective(for: id) != policy.effective(for: id)
        }
        if changed {
            monitor.policies[project] = policy
            sidebarList.objectWillChange.send()
        }
        let columns = boardColumns(for: project)
        var decisions = BoardDecision.load(project)
        let previous = decisions
        // A non-hosted running pane may not post a host transition. Keep the
        // short fallback while work is live, even if no card is probeable yet.
        let live = columns[.running]?.contains { $0.session?.activity == .running } == true
        var nextCheck = now.addingTimeInterval(live ? 15 : 120)
        var candidates: [BoardCard] = []
        var visible = Set<String>()
        for card in [.running, .needsYou, .done].flatMap({ columns[$0] ?? [] }) {
            guard let session = card.session, !session.sessionID.isEmpty else { continue }
            let sid = session.sessionID
            let manual = policy.requirement == .manual && policy.mode(for: sid) == .automatic
            if card.column != .done, let prior = decisions[card.id], prior.reason.isEmpty,
               let work = prior.work, work.status != .manual, manual || monitorPolicyChanged(sid) {
                decisions[card.id] = prior.awaitingRecheck()
                forgetWork(sid)
            }
            let decision = decisions[card.id]
            if let work = decision?.currentWork(for: session), !card.isBlocked,
               card.hasOutstandingWork || (card.column == .done) == (work.status == .done) {
                visible.insert(sid)
                if reviewItems[sid]?.snapshot != work || reviewItems[sid]?.title != card.title {
                    reviewItems[sid] = ReviewItem(project: project, title: card.title, snapshot: work, checkedAt: decision?.date ?? now)
                }
            }
            // Delivery can precede the last tracked outcome, with no new turn to probe.
            // Reconcile the saved receipt before skipping an already-Done card.
            if !manual, let decision, let task = card.taskToComplete(after: decision, index: resources.taskBoard.trackedWorkIndex, project: project) {
                _ = resources.taskBoard.updateBoardTask(task, done: true, project: project)
            }
            guard card.allowsProbe else { continue }
            if let decision {
                if decision.applies(to: session) && session.canAutoComplete {
                    if decision.work == nil || !decision.reason.isEmpty { continue }
                } else {
                    if let task = card.task, task.done, decision.sessionID == sid {
                        guard resources.taskBoard.updateBoardTask(task, done: false, project: project) else { continue }
                    }
                    decisions.removeValue(forKey: card.id)
                }
            }
            guard !manual, session.canAutoComplete, !card.isBlocked, card.task?.done != true else { continue }
            guard monitor.due(session, now: now, changed: changed) else {
                nextCheck = min(nextCheck, monitor.retryDate(sid))
                continue
            }
            candidates.append(card)
        }
        for item in reviewItems.values where item.project == project && !visible.contains(item.id) {
            forgetWork(item.id)
        }
        shareWorkNeedingAction() // Also when nothing changed: what was saved no longer counts.
        if decisions != previous { saveBoardDecisions(decisions, project: project) }
        guard !candidates.isEmpty else {
            monitor.nextProjectCheck[project] = nextCheck
            return
        }
        candidates.sort { (monitor.checked[$0.sessionID ?? ""] ?? .distantPast) < (monitor.checked[$1.sessionID ?? ""] ?? .distantPast) }
        let batch = Array(candidates.prefix(12))
        let generation = monitor.generation
        monitor.projects.insert(project)
        Task { @MainActor [weak self] in
            defer { monitor.projects.remove(project) }
            let client = WorkClient(project: project, policy: policy)
            guard let rows = try? await client.probe(batch.compactMap(\.sessionID)), let self,
                  CompletionPolicy.load(project: project) == policy, self.resources.taskBoard.tasksByProject[project] != nil else { return }
            let current = self.boardColumns(for: project)
            let eligible = current.values.flatMap { $0.filter(\.allowsProbe) }
            var latest = BoardDecision.load(project)
            let original = latest
            for card in batch {
                guard let sid = card.sessionID, let row = rows.first(where: { $0.sessionID == sid }),
                      generation[sid] == monitor.generation[sid], !monitor.processing.contains(sid),
                      latest[card.id] == decisions[card.id],
                      let live = eligible.first(where: { $0.id == card.id }), card.canApplyProbe(to: live) else { continue }
                monitor.noteCheck(row, previous: self.reviewItems[sid]?.snapshot,
                                  updated: card.session?.updatedDate, policy: policy, at: now)
                self.record(row, card: live, project: project, date: now, decisions: &latest)
            }
            if original != latest { self.saveBoardDecisions(latest, project: project) }
        }
    }

    @discardableResult
    private func record(_ snapshot: WorkSnapshot, card: BoardCard, project: String, date: Date,
                        finished: Bool = false, decisions: inout [String: BoardDecision]) -> Bool {
        let previous = decisions[card.id]
        let decision = BoardDecision.verified(snapshot, at: date, previous: previous, finished: finished)
        guard let row = decision.work, row.status != .manual else {
            // A host still flushing its transcript may not have evidence yet.
            // Don't forget an existing request because one probe was inconclusive.
            return false
        }
        if let task = card.taskToComplete(after: decision, index: resources.taskBoard.trackedWorkIndex, project: project),
           !resources.taskBoard.updateBoardTask(task, done: true, project: project) { return false }
        let sid = row.sessionID
        if previous?.work != row || previous?.reviewedDelivery != decision.reviewedDelivery {
            decisions[card.id] = decision
        }
        let item = ReviewItem(project: project, title: card.title, snapshot: row, checkedAt: date)
        if reviewItems[sid]?.snapshot != row || reviewItems[sid]?.title != card.title {
            reviewItems[sid] = item
        }
        return true
    }
}

/// Hold onto the pane the reader opened, even when it finishes or leaves the sidebar.
/// A running snapshot is never a Board decision or an actionable review.
struct InProgressTarget: Identifiable {
    let id: String
    let pane: SessionPane
}

@MainActor
extension Workspace {
    @discardableResult
    func inspectInProgress(_ pane: SessionPane, sessionID: String) -> Bool {
        guard inProgressPane(sessionID: sessionID) === pane, ownsSessionEdits(pane, sessionID: sessionID),
              !pane.changesStore.sessionFiles.isEmpty else { return false }
        inProgressTarget = InProgressTarget(id: sessionID, pane: pane)
        return true
    }

    func currentReviewForInspection(sessionID: String) -> ReviewItem? {
        guard let item = reviewItems[sessionID], item.id == sessionID, item.snapshot.showsChange,
              !resources.sessionHistory.hiddenFolders.contains(item.project), let pane = panes.first(where: { $0.sessionID == sessionID }),
              projectPath(for: pane) == item.project, rowFacts.activity(for: .pane(pane)) == .idle,
              (try? liveCard(item)) != nil else { return nil }
        return item
    }

    private func liveCard(_ item: ReviewItem) throws -> BoardCard {
        guard reviewItems[item.id]?.snapshot == item.snapshot,
              reviewItems[item.id]?.project == item.project,
              FolderTrust.shared.isTrusted(item.project) else { throw ReviewError.changed }
        let columns = boardColumns(for: item.project)
        let cards = [.needsYou, .running, .done].flatMap { columns[$0] ?? [] }
        let decisions = BoardDecision.load(item.project)
        guard let card = cards.first(where: { $0.sessionID == item.id && !$0.isBlocked }),
              decisions[card.id]?.currentWork(for: card.session) == item.snapshot else {
            throw ReviewError.changed
        }
        return card
    }

    func loadReview(_ item: ReviewItem, since: String?) async throws -> ReviewDetail {
        _ = try liveCard(item)
        let client = WorkClient(project: item.project, policy: .load(project: item.project))
        let detail = try await client.detail(item, since: since)
        _ = try liveCard(item)
        return detail
    }

    /// Every change the Inbox can show: each session's current change plus the
    /// changes it already delivered. Earlier ones are receipts, never actions.
    var deliveryItems: [ReviewItem] {
        reviewItems.values.flatMap { item -> [ReviewItem] in
            let earlier = (item.snapshot.changes ?? []).map { change in
                ReviewItem(project: item.project, title: change.title.isEmpty ? item.title : change.title,
                                snapshot: change,
                                checkedAt: change.changedAt.map(Date.init(timeIntervalSince1970:)) ?? item.checkedAt)
            }
            return [item] + earlier
        }
    }

    /// Open the current change for review; an earlier delivered change opens
    /// its PR, or the session that made it.
    func showReview(_ item: ReviewItem) {
        if reviewItems[item.id]?.changeKey == item.changeKey { return showReview(sessionID: item.id) }
        if let url = item.snapshot.prURL {
            NSWorkspace.shared.open(url)
            return
        }
        if let saved = savedSession(item.id), saved.normalizedProjectPath == item.project { _ = open(saved) }
    }

    /// Recheck the exact PR revision the reader inspected right before a human
    /// GitHub decision: same project, trust, idle session, Board work and checks.
    func validateHumanReview(_ item: ReviewItem) async throws {
        let work = item.snapshot
        guard work.source == .pullRequest, work.number > 0, work.status != .done, work.status != .unverified,
              !work.head.isEmpty else { throw ReviewError.changed }
        _ = try liveCard(item)
        try await refreshReview(item)
        guard reviewItems[item.id]?.snapshot == work else { throw ReviewError.changed }
        _ = try liveCard(item)
    }

    /// After a human decision on GitHub: hand requested changes to the session
    /// that made the PR, then let the monitor read the new review state.
    func humanReviewSubmitted(_ item: ReviewItem, feedback: String?) async throws {
        defer { refreshBoardCompletion(project: item.project) }
        let text = feedback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return forgetWork(item.id) }
        try await requestChanges(item, feedback: "Changes requested on GitHub PR #\(item.snapshot.number):\n\n\(text)")
    }

    func refreshReview(_ item: ReviewItem) async throws {
        try await updateReview(item, finish: false)
    }

    func mergeAndComplete(_ item: ReviewItem) async throws {
        guard item.snapshot.status == .review, item.snapshot.canMerge || item.snapshot.canAccept else {
            throw ReviewError.changed
        }
        try await updateReview(item, finish: true)
    }

    private func updateReview(_ item: ReviewItem, finish: Bool) async throws {
        let card = try liveCard(item)
        let id = item.id
        guard workMonitor.processing.insert(id).inserted else { throw ReviewError.changed }
        defer { workMonitor.processing.remove(id) }
        workMonitor.generation[id, default: 0] &+= 1
        let now = Date()
        let client = WorkClient(project: item.project, policy: .load(project: item.project))
        let result: WorkSnapshot
        if finish {
            result = try await client.finish(item)
        } else {
            result = try await client.probe([id])[0]
        }
        let current = try liveCard(item)
        guard result.sessionID == id,
              CompletionPolicy.load(project: item.project).effective(for: id) == client.policy.effective(for: id),
              card.canApplyProbe(to: current) else { throw ReviewError.changed }
        // A past decision is a receipt, not permission to reopen a completed
        // task just because a fresh probe would ask for review on a new card.
        if !card.allowsProbe || !current.allowsProbe { return }
        var decisions = BoardDecision.load(item.project)
        guard record(result, card: current, project: item.project, date: now, finished: finish, decisions: &decisions) else {
            throw ReviewError(error: "Could not confirm completion. Check the session and refresh.")
        }
        saveBoardDecisions(decisions, project: item.project)
        workMonitor.forget(id)  // The reader is on it: back to minute checks.
        workMonitor.checked[id] = now
    }

    func requestChanges(_ item: ReviewItem, feedback: String) async throws {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = item.id
        guard item.snapshot.status != .done, item.snapshot.status != .unverified, !text.isEmpty,
              workMonitor.processing.insert(id).inserted else { throw ReviewError.changed }
        defer { workMonitor.processing.remove(id) }
        workMonitor.generation[id, default: 0] &+= 1
        _ = try liveCard(item)
        let existing = panes.first { $0.sessionID == id }
        guard let pane = existing ?? resources.sessionHistory.historyByID[id].flatMap({ open($0, select: false) }),
              pane.sessionID == id else {
            throw ReviewError(error: "Open the original session to send feedback.")
        }
        let composer = pane.composer
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while composer.connection == .starting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try liveCard(item)
        guard pane.sessionID == id, panes.contains(where: { $0 === pane }),
              composer.connection == .attached, !composer.isBusy else {
            throw ReviewError(error: "The original session is not ready for feedback.")
        }
        let revision = item.snapshot.head.isEmpty ? "" : " on \(item.snapshot.head.prefix(10))"
        let message = "Review feedback\(revision). Please revise the change and verify it:\n\n" + text
        let accepted: Bool = await withCheckedContinuation { continuation in
            composer.request("submit", [message, composer.sendMode]) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
        guard accepted else { throw ReviewError(error: "The session did not accept feedback.") }
        composer.noteUserSubmit()
        forgetWork(id)
    }
}

extension BoardCard {
    /// Only task-file writes require a current work snapshot. A missing file publishes
    /// an empty list; Git review and saving human receipts never depend on this watcher.
    func taskToComplete(after decision: BoardDecision, index: TrackedWorkIndex, project: String) -> BoardTask? {
        guard let task, !task.done, task.sessionID == decision.sessionID, !isBlocked,
              index.loadedProjects.contains(project), !hasOutstandingWork,
              decision.currentWork(for: session)?.status == .done else { return nil }
        return task
    }

    /// A new turn, task edit, failure, dependency or changed plan invalidates the result.
    /// Independent outcome edits don't invalidate a merge. Use the live card for task closure.
    func canApplyProbe(to current: Self) -> Bool {
        id == current.id && sessionID == current.sessionID && task == current.task && !current.isBlocked
            && current.session?.canAutoComplete == true && session?.updatedDate == current.session?.updatedDate
    }
}
