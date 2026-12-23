import AppKit
import Combine
import Foundation

struct PCodeReviewError: LocalizedError, Decodable {
    let error: String
    var errorDescription: String? { error }
    static let changed = Self(error: "The session or its delivery policy changed.")
}

/// One JSON line per session. The host command is launched in the project's own
/// environment, just like the Board probe (including project-specific gh auth).
struct PCodeWorkClient: Sendable {
    let project: String
    let policy: PCodeCompletionPolicy

    private func run<T: Decodable & Sendable>(
        _ action: String, _ args: [String], as type: T.Type
    ) async throws -> [T] {
        try await Task.detached(priority: action == "probe" ? .utility : .userInitiated) {
            guard PCodeFolderTrust.shared.isTrusted(project) else {
                throw PCodeReviewError(error: "Trust this project before inspecting its work.")
            }
            let data = try JSONEncoder().encode(policy)
            let command = ["--session-work", project, String(decoding: data, as: UTF8.self), action] + args
            let result = PCodeNativeCommands.runPcode(command, directory: project, timeout: 55)
            let decoder = JSONDecoder()
            var rows: [T] = []
            var failure: PCodeReviewError?
            for line in result.output.split(separator: "\n") {
                let data = Data(line.utf8)
                if let value = try? decoder.decode(type, from: data) {
                    rows.append(value)
                } else if let error = try? decoder.decode(PCodeReviewError.self, from: data) {
                    failure = error
                }
            }
            guard result.status == 0, !rows.isEmpty else {
                throw failure ?? PCodeReviewError(error: "Pcode could not verify this work. Check the project and try again.")
            }
            return rows
        }.value
    }

    func probe(_ ids: [String]) async throws -> [PCodeWorkSnapshot] {
        try await run("probe", ids, as: PCodeWorkSnapshot.self)
    }

    func detail(_ item: PCodeReviewItem, since: String?) async throws -> PCodeReviewDetail {
        let receipt = item.snapshot.status == .done
        let args = [item.id, receipt ? item.snapshot.head : item.snapshot.revision] + (since.map { [$0] } ?? [])
        return try await run(receipt ? "receipt" : "detail", args, as: PCodeReviewDetail.self)[0]
    }

    func finish(_ item: PCodeReviewItem) async throws -> PCodeWorkSnapshot {
        var args = [item.id, item.snapshot.revision]
        if let viewer = item.snapshot.viewer, !viewer.isEmpty { args.append(viewer) }
        return try await run("finish", args, as: PCodeWorkSnapshot.self)[0]
    }
}

/// Bounded, app-local scheduling only. Verified outcomes live in the existing
/// Board decisions, not in a second issue database. No polling per row or view.
final class PCodeWorkMonitor {
    private var subscriptions = Set<AnyCancellable>()
    var projects: Set<String> = []
    var processing: Set<String> = []
    var checked: [String: Date] = [:]
    var policies: [String: PCodeCompletionPolicy] = [:]
    var generation: [String: UInt64] = [:]
    var lastProjectCheck: [String: Date] = [:]
    var nextProjectCheck: [String: Date] = [:]
    var noEvidence = Set<String>()

    func start(_ workspace: PCodeWorkspace) {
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
                           PCodeHostWatcher.shared.$statuses.map { $0.mapValues(\.state) }.removeDuplicates())
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak workspace] _ in workspace?.refreshSessionWork() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak workspace] _ in workspace?.refreshSessionWork() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .pcodeCompletionPolicyChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak workspace] note in
                if let project = note.object as? String { workspace?.refreshBoardCompletion(project: project) }
            }.store(in: &subscriptions)
    }

    func settled(_ id: String, in workspace: PCodeWorkspace) {
        guard !subscriptions.isEmpty else { return }
        // Let the host flush its final records before probing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak workspace] in
            guard let workspace, let project = workspace.reviewProject(id) else { return }
            workspace.workMonitor.generation[id, default: 0] &+= 1
            workspace.workMonitor.checked.removeValue(forKey: id)
            workspace.workMonitor.noEvidence.remove(id)
            workspace.refreshBoardCompletion(project: project)
        }
    }

    // No delivery evidence is common for ordinary chat. Retry after the host
    // flushes, then back off; real reviews and pending PRs keep minute checks.
    func retryDate(_ id: String) -> Date {
        guard let last = checked[id] else { return .distantPast }
        return last.addingTimeInterval(noEvidence.contains(id) ? 300 : 60)
    }

    func due(_ session: PCodeBoardSessionSnapshot, now: Date, changed: Bool) -> Bool {
        guard !session.sessionID.isEmpty, !processing.contains(session.sessionID) else { return false }
        guard !changed, let last = checked[session.sessionID] else { return true }
        return last < (session.updatedDate ?? .distantPast) || now >= retryDate(session.sessionID)
    }
}

extension PCodeWorkspace {
    var reviewQueue: [PCodeReviewItem] {
        reviewItems.values.filter { $0.snapshot.status.needsAction }.sorted {
            if $0.snapshot.status != $1.snapshot.status { return $0.snapshot.status == .blocked }
            if $0.checkedAt != $1.checkedAt { return $0.checkedAt < $1.checkedAt }
            return $0.id < $1.id
        }
    }

    func showReview(sessionID: String) {
        guard reviewItems[sessionID] != nil else { return }
        reviewTarget = PCodeReviewTarget(id: sessionID)
    }

    fileprivate func reviewProject(_ id: String) -> String? {
        if let pane = panes.first(where: { $0.sessionID == id }) { return projectPath(for: pane) }
        return resources.sessionHistory.historyByID[id]?.normalizedProjectPath ?? reviewItems[id]?.project
    }

    func reviewOverride(sessionID: String) -> PCodeReviewMode? {
        for policy in workMonitor.policies.values {
            if let mode = policy.overrides?[sessionID] { return mode }
        }
        return nil
    }

    func setReviewOverride(_ mode: PCodeReviewMode?, sessionID: String) {
        guard let project = reviewProject(sessionID), !project.isEmpty else { return }
        var policy = PCodeCompletionPolicy.load(project: project)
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
        workMonitor.checked.removeValue(forKey: sid)
        workMonitor.noEvidence.remove(sid)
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
        let policy = PCodeCompletionPolicy.load(project: project)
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
        var decisions = PCodeBoardDecision.load(project)
        let previous = decisions
        // A non-hosted running pane may not post a host transition. Keep the
        // short fallback while work is live, even if no card is probeable yet.
        let live = columns[.running]?.contains { $0.session?.activity == .running } == true
        var nextCheck = now.addingTimeInterval(live ? 15 : 120)
        var candidates: [PCodeBoardCard] = []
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
                    reviewItems[sid] = PCodeReviewItem(project: project, title: card.title, snapshot: work, checkedAt: decision?.date ?? now)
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
            let client = PCodeWorkClient(project: project, policy: policy)
            guard let rows = try? await client.probe(batch.compactMap(\.sessionID)), let self,
                  PCodeCompletionPolicy.load(project: project) == policy, self.resources.taskBoard.tasksByProject[project] != nil else { return }
            let current = self.boardColumns(for: project)
            let eligible = current.values.flatMap { $0.filter(\.allowsProbe) }
            var latest = PCodeBoardDecision.load(project)
            let original = latest
            for card in batch {
                guard let sid = card.sessionID, let row = rows.first(where: { $0.sessionID == sid }),
                      generation[sid] == monitor.generation[sid], !monitor.processing.contains(sid),
                      latest[card.id] == decisions[card.id],
                      let live = eligible.first(where: { $0.id == card.id }), card.canApplyProbe(to: live) else { continue }
                if row.status == .manual, monitor.checked[sid] != nil, self.reviewItems[sid] == nil {
                    monitor.noEvidence.insert(sid)
                } else {
                    monitor.noEvidence.remove(sid)
                }
                monitor.checked[sid] = now
                self.record(row, card: live, project: project, date: now, decisions: &latest)
            }
            if original != latest { self.saveBoardDecisions(latest, project: project) }
        }
    }

    @discardableResult
    private func record(_ snapshot: PCodeWorkSnapshot, card: PCodeBoardCard, project: String, date: Date,
                        finished: Bool = false, decisions: inout [String: PCodeBoardDecision]) -> Bool {
        let previous = decisions[card.id]
        let decision = PCodeBoardDecision.verified(snapshot, at: date, previous: previous, finished: finished)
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
        let item = PCodeReviewItem(project: project, title: card.title, snapshot: row, checkedAt: date)
        if reviewItems[sid]?.snapshot != row || reviewItems[sid]?.title != card.title {
            reviewItems[sid] = item
        }
        return true
    }
}

/// Hold onto the pane the reader opened, even when it finishes or leaves the sidebar.
/// A running snapshot is never a Board decision or an actionable review.
struct PCodeInProgressTarget: Identifiable {
    let id: String
    let pane: PCodeSessionPane
}

@MainActor
extension PCodeWorkspace {
    @discardableResult
    func inspectInProgress(_ pane: PCodeSessionPane, sessionID: String) -> Bool {
        guard inProgressPane(sessionID: sessionID) === pane, ownsSessionEdits(pane, sessionID: sessionID),
              !pane.changesStore.sessionFiles.isEmpty else { return false }
        inProgressTarget = PCodeInProgressTarget(id: sessionID, pane: pane)
        return true
    }

    func currentReviewForInspection(sessionID: String) -> PCodeReviewItem? {
        guard let item = reviewItems[sessionID], item.id == sessionID, item.snapshot.showsChange,
              !resources.sessionHistory.hiddenFolders.contains(item.project), let pane = panes.first(where: { $0.sessionID == sessionID }),
              projectPath(for: pane) == item.project, rowFacts.activity(for: .pane(pane)) == .idle,
              (try? liveCard(item)) != nil else { return nil }
        return item
    }

    private func liveCard(_ item: PCodeReviewItem) throws -> PCodeBoardCard {
        guard reviewItems[item.id]?.snapshot == item.snapshot,
              reviewItems[item.id]?.project == item.project,
              PCodeFolderTrust.shared.isTrusted(item.project) else { throw PCodeReviewError.changed }
        let columns = boardColumns(for: item.project)
        let cards = [.needsYou, .running, .done].flatMap { columns[$0] ?? [] }
        let decisions = PCodeBoardDecision.load(item.project)
        guard let card = cards.first(where: { $0.sessionID == item.id && !$0.isBlocked }),
              decisions[card.id]?.currentWork(for: card.session) == item.snapshot else {
            throw PCodeReviewError.changed
        }
        return card
    }

    func loadReview(_ item: PCodeReviewItem, since: String?) async throws -> PCodeReviewDetail {
        _ = try liveCard(item)
        let client = PCodeWorkClient(project: item.project, policy: .load(project: item.project))
        let detail = try await client.detail(item, since: since)
        _ = try liveCard(item)
        return detail
    }

    /// Every change the Inbox can show: each session's current change plus the
    /// changes it already delivered. Earlier ones are receipts, never actions.
    var deliveryItems: [PCodeReviewItem] {
        reviewItems.values.flatMap { item -> [PCodeReviewItem] in
            let earlier = (item.snapshot.changes ?? []).map { change in
                PCodeReviewItem(project: item.project, title: change.title.isEmpty ? item.title : change.title,
                                snapshot: change,
                                checkedAt: change.changedAt.map(Date.init(timeIntervalSince1970:)) ?? item.checkedAt)
            }
            return [item] + earlier
        }
    }

    /// Open the current change for review; an earlier delivered change opens
    /// its PR, or the session that made it.
    func showReview(_ item: PCodeReviewItem) {
        if reviewItems[item.id]?.changeKey == item.changeKey { return showReview(sessionID: item.id) }
        if let url = item.snapshot.prURL {
            PCodeWebLinks(workspace: self, projectPath: item.project).open(url)
            return
        }
        if let saved = savedSession(item.id), saved.normalizedProjectPath == item.project { _ = open(saved) }
    }

    /// Recheck the exact PR revision the reader inspected right before a human
    /// GitHub decision: same project, trust, idle session, Board work and checks.
    func validateHumanReview(_ item: PCodeReviewItem) async throws {
        let work = item.snapshot
        guard work.source == .pullRequest, work.number > 0, work.status != .done, work.status != .unverified,
              !work.head.isEmpty else { throw PCodeReviewError.changed }
        _ = try liveCard(item)
        try await refreshReview(item)
        guard reviewItems[item.id]?.snapshot == work else { throw PCodeReviewError.changed }
        _ = try liveCard(item)
    }

    /// After a human decision on GitHub: hand requested changes to the session
    /// that made the PR, then let the monitor read the new review state.
    func humanReviewSubmitted(_ item: PCodeReviewItem, feedback: String?) async throws {
        defer { refreshBoardCompletion(project: item.project) }
        let text = feedback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return forgetWork(item.id) }
        try await requestChanges(item, feedback: "Changes requested on GitHub PR #\(item.snapshot.number):\n\n\(text)")
    }

    func refreshReview(_ item: PCodeReviewItem) async throws {
        try await updateReview(item, finish: false)
    }

    func mergeAndComplete(_ item: PCodeReviewItem) async throws {
        guard item.snapshot.status == .review, item.snapshot.canMerge || item.snapshot.canAccept else {
            throw PCodeReviewError.changed
        }
        try await updateReview(item, finish: true)
    }

    private func updateReview(_ item: PCodeReviewItem, finish: Bool) async throws {
        let card = try liveCard(item)
        let id = item.id
        guard workMonitor.processing.insert(id).inserted else { throw PCodeReviewError.changed }
        defer { workMonitor.processing.remove(id) }
        workMonitor.generation[id, default: 0] &+= 1
        let now = Date()
        let client = PCodeWorkClient(project: item.project, policy: .load(project: item.project))
        let result: PCodeWorkSnapshot
        if finish {
            result = try await client.finish(item)
        } else {
            result = try await client.probe([id])[0]
        }
        let current = try liveCard(item)
        guard result.sessionID == id,
              PCodeCompletionPolicy.load(project: item.project).effective(for: id) == client.policy.effective(for: id),
              card.canApplyProbe(to: current) else { throw PCodeReviewError.changed }
        // A past decision is a receipt, not permission to reopen a completed
        // task just because a fresh probe would ask for review on a new card.
        if !card.allowsProbe || !current.allowsProbe { return }
        var decisions = PCodeBoardDecision.load(item.project)
        guard record(result, card: current, project: item.project, date: now, finished: finish, decisions: &decisions) else {
            throw PCodeReviewError(error: "Could not confirm completion. Check the session and refresh.")
        }
        saveBoardDecisions(decisions, project: item.project)
        workMonitor.checked[id] = now
    }

    func requestChanges(_ item: PCodeReviewItem, feedback: String) async throws {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = item.id
        guard item.snapshot.status != .done, item.snapshot.status != .unverified, !text.isEmpty,
              workMonitor.processing.insert(id).inserted else { throw PCodeReviewError.changed }
        defer { workMonitor.processing.remove(id) }
        workMonitor.generation[id, default: 0] &+= 1
        _ = try liveCard(item)
        let existing = panes.first { $0.sessionID == id }
        guard let pane = existing ?? resources.sessionHistory.historyByID[id].flatMap({ open($0, select: false) }),
              pane.sessionID == id else {
            throw PCodeReviewError(error: "Open the original session to send feedback.")
        }
        let composer = pane.composer
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while composer.connection == .starting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try liveCard(item)
        guard pane.sessionID == id, panes.contains(where: { $0 === pane }),
              composer.connection == .attached, !composer.isBusy else {
            throw PCodeReviewError(error: "The original session is not ready for feedback.")
        }
        let revision = item.snapshot.head.isEmpty ? "" : " on \(item.snapshot.head.prefix(10))"
        let message = "Review feedback\(revision). Please revise the change and verify it:\n\n" + text
        let accepted: Bool = await withCheckedContinuation { continuation in
            composer.request("submit", [message, composer.sendMode]) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
        guard accepted else { throw PCodeReviewError(error: "The session did not accept feedback.") }
        composer.noteUserSubmit()
        forgetWork(id)
    }
}

extension PCodeBoardCard {
    /// Only task-file writes require a current work snapshot. A missing file publishes
    /// an empty list; Git review and saving human receipts never depend on this watcher.
    func taskToComplete(after decision: PCodeBoardDecision, index: PCodeTrackedWorkIndex, project: String) -> PCodeTask? {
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
