import Foundation
import Testing
@testable import Pcode

@Suite
struct WorkTests {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func session(_ activity: SessionPane.Activity = .idle, unread: Bool = false,
                         pending: Int = 0, attention: SessionAttention? = nil,
                         later: Bool = false) -> BoardSessionSnapshot {
        BoardSessionSnapshot(
            sessionID: "s", paneID: nil, title: "Change", activity: activity,
            failureReason: nil, isUnread: unread, isOpenPane: false, isHosted: false,
            worktreeName: "topic", planCompleted: 0, planTotal: pending, planHeadline: nil,
            updatedDate: later ? date.addingTimeInterval(1) : date, attention: attention
        )
    }

    private func work(_ status: WorkSnapshot.Status, id: String = "s") -> WorkSnapshot {
        WorkSnapshot(sessionID: id, status: status, reason: "Reason", source: .local, head: "123")
    }

    @Test func legacyPolicyAndOverrides() throws {
        let legacy = #"{"requirement":"pushed","baseline":"stable","requirePush":false,"requireCI":true,"readOnly":false}"#
        var policy = try JSONDecoder().decode(CompletionPolicy.self, from: Data(legacy.utf8))
        #expect(policy.mode(for: "s") == .automatic)
        #expect(policy.requirement == .pushed && policy.requireCI && !policy.readOnly)
        policy.review = .pullRequest
        policy.overrides = ["s": .automatic, "other": .local]
        let data = try JSONEncoder().encode(policy)
        let restored = try JSONDecoder().decode(CompletionPolicy.self, from: data)
        #expect(restored.mode(for: "s") == .automatic)
        #expect(restored.mode(for: "other") == .local)
        #expect(restored.mode(for: "third") == .pullRequest)
        policy.overrides?["other"] = .pullRequest
        #expect(policy.effective(for: "s") == restored.effective(for: "s"))
        #expect(policy.effective(for: "other") != restored.effective(for: "other"))
    }

    @Test func nativeWireSnapshotAndLinks() throws {
        let json = #"{"sessionID":"s","status":"review","reason":"Ready","source":"pullRequest","branch":"patch","base":"main","head":"123","baseOID":"456","revision":"r","url":"https://github.com/example/project/pull/42","number":42,"title":"Update","checks":"SUCCESS","reviews":"APPROVED","canMerge":true,"canAccept":false}"#
        var snapshot = try JSONDecoder().decode(WorkSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.status.needsAction && snapshot.canMerge && snapshot.prURL != nil)
        #expect(snapshot.status.label == "Review" && snapshot.githubReviewLabel == "Approved on GitHub")
        #expect(snapshot.checksLabel == "Checks passed")
        snapshot.reviews = "REVIEW_REQUIRED"
        snapshot.checks = "Actions: PENDING"
        #expect(snapshot.githubReviewLabel == "Approval required on GitHub")
        #expect(snapshot.checksLabel == "Actions pending")
        snapshot.reviews = "NONE"
        snapshot.checks = "NONE · Actions: SUCCESS"
        #expect(snapshot.githubReviewLabel == "No GitHub review decision")
        #expect(snapshot.checksLabel == "Actions passed")
        for url in ["file:///tmp/change", "https://github.com@foo.test/", "https://example.test/path"] {
            snapshot.url = url
            #expect(snapshot.prURL == nil)
        }
    }

    @Test func inboxMarkDoneOnlySettlesItsOwnIdleCard() {
        let item = ReviewItem(project: "/repo", title: "Change", snapshot: work(.blocked), checkedAt: date)
        func card(_ session: BoardSessionSnapshot, _ column: TaskColumn = .needsYou) -> BoardCard {
            BoardCard(id: "session:s", task: nil, session: session, column: column, title: "Change",
                           blockerIDs: [], blockerTitles: [], needsYouReason: nil, worktreeName: nil,
                           planLabel: nil, planHeadline: nil, updatedDate: date)
        }
        #expect(card(session()).canMarkDone(item))
        #expect(!card(session(.running)).canMarkDone(item))
        #expect(!card(session(pending: 1)).canMarkDone(item))
        #expect(!card(session(), .done).canMarkDone(item))
        let other = ReviewItem(project: "/repo", title: "Other", snapshot: work(.blocked, id: "t"), checkedAt: date)
        #expect(!card(session()).canMarkDone(other))
    }

    @Test func unverifiedSessionIsSearchableAndRecheckedWithoutAskingForReview() throws {
        let raw = #"{"sessionID":"s","status":"unverified","reason":"Evidence unavailable","source":"session","branch":"","base":"","head":"","baseOID":"","revision":"","url":"","number":0,"title":"","checks":"","reviews":"","canMerge":false,"canAccept":false}"#
        let row = try JSONDecoder().decode(WorkSnapshot.self, from: Data(raw.utf8))
        let item = ReviewItem(project: "/repo", title: "Run", snapshot: row, checkedAt: date)
        #expect(item.matchesSessionWork(""))
        #expect(item.matchesSessionWork("unverified"))
        #expect(item.matchesSessionWork("evidence"))
        #expect(!item.matchesSessionWork("blocked"))
        #expect(InboxProjection(history: [], resolved: [], persisted: [:], queue: [item]).count == 0)

        let cached = BoardDecision.verified(work(.blocked), at: date, previous: nil, finished: false)
        let monitor = WorkMonitor()
        #expect(monitor.due(session(), now: date, changed: false))
        let refreshed = BoardDecision.verified(row, at: date, previous: cached, finished: false)
        #expect(refreshed.currentWork(for: session()) == row && refreshed.reason.isEmpty)
        monitor.checked["s"] = date
        #expect(!monitor.due(session(), now: date, changed: false))
        #expect(monitor.due(session(), now: date.addingTimeInterval(60), changed: false))
    }

    @Test func runningEditsSupersedeReviewUntilTheSameSessionsNewDecision() {
        for status in [WorkSnapshot.Status.waiting, .unverified, .review, .blocked, .done] {
            let row = WorkSnapshot(sessionID: "s", status: status, reason: "PR status", source: .pullRequest, number: 42)
            let decision = BoardDecision(sessionID: "s", date: date, reason: row.reason, work: row)
            #expect(decision.currentWork(for: session(.running)) == nil)
            #expect(decision.currentWork(for: session(.waiting)) == nil)
            #expect(decision.currentWork(for: session(later: true)) == nil)
            #expect(decision.currentWork(for: session()) == row)
            #expect(row.status.needsAction == (status == .review || status == .blocked))
        }
    }

    @Test func oneDecisionPerSessionIncludingPersistedQuestions() {
        let current = SessionAttention(id: "q", sessionID: "s", kind: "question", message: "Which?")
        let stale = SessionAttention(id: "old", sessionID: "s", kind: "failed", message: "Old turn")
        let done = SessionAttention(id: "end", sessionID: "other", kind: "completed", message: "Done")
        let queue = [work(.review), work(.blocked, id: "b"), work(.waiting, id: "w"), work(.done, id: "d")].map {
            ReviewItem(project: "/repo", title: "Run", snapshot: $0, checkedAt: date)
        }
        let inbox = InboxProjection(history: [stale, done], resolved: [], persisted: ["s": current], queue: queue)
        #expect(inbox.count == 2)
        #expect(inbox.requests == [current])
        #expect(inbox.work.map(\.id) == ["b"])
        let after = InboxProjection(history: [current, done], resolved: ["q"], persisted: [:], queue: queue)
        #expect(after.requests.isEmpty)
        #expect(after.work.map(\.id) == ["s", "b"])
    }

    @Test func pendingVerificationAndDoneDoNotRequireAHumanEvenWhenUnread() throws {
        for linked in [true, false] {
            for status in [WorkSnapshot.Status.waiting, .unverified, .done, .blocked, .review] {
                let key = linked ? "task:linked01" : "session:s"
                let decision = BoardDecision(sessionID: "s", date: date, reason: status == .done ? "Merged" : "", work: work(status))
                let persisted = try JSONDecoder().decode(BoardDecision.self, from: JSONEncoder().encode(decision))
                let tasks = linked ? [BoardTask(id: "linked01", title: "Task", done: status == .done, sessionID: "s")] : []
                for unread in [true, false] {
                    let board = TaskBoard.buildColumns(tasks: tasks, sessions: [session(unread: unread)], decisions: [key: persisted])
                    let expected: TaskColumn = status == .done ? .done : (status == .waiting || status == .unverified ? .running : .needsYou)
                    #expect(board[expected]?.map(\.id) == [key])
                    #expect(board[.needsYou]?.count == (status.needsAction ? 1 : 0))
                }
                let question = SessionAttention(id: "q", sessionID: "s", kind: "blocked", message: "Needs help")
                for stale in [session(.failed), session(.waiting), session(pending: 1), session(attention: question), session(later: true)] {
                    #expect(persisted.currentWork(for: stale) == nil)
                    let board = TaskBoard.buildColumns(tasks: tasks, sessions: [stale], decisions: [key: persisted])
                    #expect(board[.done]?.isEmpty == true)
                    #expect(board[.running]?.isEmpty == true)
                }
            }
        }
    }

    @Test func policyRecheckKeepsClosedReadSessionDiscoverableEvenIfFirstProbeFails() throws {
        let pending = BoardDecision(sessionID: "s", date: date, reason: "", work: work(.review),
                                         reviewedDelivery: "old-policy")
        let key = "session:s"
        let oldCard = try #require(TaskBoard.buildColumns(tasks: [], sessions: [session()],
                                                               decisions: [key: pending])[.needsYou]?.first)
        let data = try JSONEncoder().encode(pending.awaitingRecheck())
        let retry = try JSONDecoder().decode(BoardDecision.self, from: data)
        #expect(retry.currentWork(for: session()) == nil && retry.reviewedDelivery == nil)
        #expect(retry.work?.status == .manual && retry.reason.isEmpty)
        let board = TaskBoard.buildColumns(tasks: [], sessions: [session()], decisions: [key: retry])
        let stillEligible = try #require(board[.needsYou]?.first)
        #expect(oldCard.canApplyProbe(to: stillEligible))
        let verified = BoardDecision.verified(work(.done), at: date, previous: retry, finished: false)
        let refreshed = TaskBoard.buildColumns(tasks: [], sessions: [session()], decisions: [key: verified])
        #expect(refreshed[.done]?.first?.id == key)
    }

    @Test func backgroundProbeIgnoresReadStateButNotNewWork() throws {
        let linked = BoardTask(id: "linked01", title: "Task", sessionID: "s")
        func card(_ snapshot: BoardSessionSnapshot) throws -> BoardCard {
            try #require(TaskBoard.buildColumns(tasks: [linked], sessions: [snapshot]).values.flatMap { $0 }.first)
        }
        let original = try card(session(unread: true))
        #expect(try original.canApplyProbe(to: card(session())))
        for next in [session(later: true), session(.running), session(.waiting), session(.failed), session(pending: 1)] {
            #expect(try !original.canApplyProbe(to: card(next)))
        }
        let monitor = WorkMonitor()
        monitor.checked["s"] = date
        #expect(!monitor.due(session(), now: date, changed: false))
        #expect(monitor.due(session(later: true), now: date, changed: false))
        #expect(monitor.due(session(), now: date, changed: true))
        monitor.processing.insert("s")
        #expect(!monitor.due(session(), now: date, changed: true))
    }

    @Test func onlyUnchangedNoEvidenceSessionsBackOff() {
        let monitor = WorkMonitor()
        monitor.noteCheck(work(.manual), previous: nil, at: date)
        #expect(monitor.due(session(), now: date.addingTimeInterval(60), changed: false))
        monitor.noteCheck(work(.manual), previous: nil, at: date)
        #expect(!monitor.due(session(), now: date.addingTimeInterval(60), changed: false))
        #expect(monitor.due(session(), now: date.addingTimeInterval(300), changed: false))
        #expect(monitor.due(session(later: true), now: date.addingTimeInterval(2), changed: false))
        #expect(monitor.due(session(), now: date, changed: true))
    }

    @Test func repeatedLocalVerdictsBackOffButReviewsAndPullRequestsDoNot() {
        func interval(_ monitor: WorkMonitor) -> TimeInterval { monitor.retryDate("s").timeIntervalSince(date) }
        for status in [WorkSnapshot.Status.unverified, .blocked] {
            let monitor = WorkMonitor()
            var seen: [TimeInterval] = []
            var previous: WorkSnapshot?
            for _ in 0..<5 {
                monitor.noteCheck(work(status), previous: previous, at: date)
                previous = work(status)
                seen.append(interval(monitor))
            }
            #expect(seen == [60, 120, 240, 300, 300])
            #expect(monitor.due(session(later: true), now: date.addingTimeInterval(2), changed: false))
            monitor.noteCheck(work(.review), previous: previous, at: date)
            #expect(interval(monitor) == 60)
        }
        let monitor = WorkMonitor()
        func check(updated: Date? = nil, policy: CompletionPolicy = CompletionPolicy()) -> TimeInterval {
            monitor.noteCheck(work(.blocked), previous: work(.blocked), updated: updated, policy: policy, at: date)
            return interval(monitor)
        }
        #expect([check(), check(), check()] == [60, 120, 240])
        #expect(check(updated: date.addingTimeInterval(1)) == 60)  // A new turn, even with the same answer.
        #expect(check() == 120)
        monitor.resetIntervals()
        #expect(interval(monitor) == 60)
        var ci = CompletionPolicy()
        ci.requireCI = true
        #expect([check(policy: ci), check(policy: ci)] == [60, 60])
        var pullRequest = work(.blocked)
        pullRequest.source = .pullRequest
        for snapshot in [work(.review), work(.waiting), pullRequest] {
            let monitor = WorkMonitor()
            for _ in 0..<3 { monitor.noteCheck(snapshot, previous: snapshot, at: date) }
            #expect(interval(monitor) == 60)
        }
    }

    @Test func aPendingMergeOnlyClearsItsOwnVerifiedAcknowledgement() throws {
        var waiting = work(.waiting)
        waiting.deliveryID = "turn+range+policy"
        let pending = BoardDecision.verified(waiting, at: date, previous: nil, finished: true)
        let restored = try JSONDecoder().decode(BoardDecision.self, from: JSONEncoder().encode(pending))
        #expect(restored.reviewedDelivery == waiting.deliveryID && restored.reason.isEmpty)
        var blocked = waiting
        blocked.status = .blocked
        let blockedAgain = BoardDecision.verified(blocked, at: date, previous: restored, finished: false)
        #expect(blockedAgain.work?.status == .blocked && blockedAgain.reviewedDelivery == waiting.deliveryID)
        var delivered = waiting
        delivered.status = .review
        delivered.canAccept = true
        let done = BoardDecision.verified(delivered, at: date, previous: blockedAgain, finished: false)
        #expect(done.work?.status == .done && !done.reason.isEmpty && done.work?.canAccept == false)
        #expect(BoardDecision.verified(delivered, at: date, previous: nil, finished: false).work == delivered)
        var changed = delivered
        changed.deliveryID = "another-policy"
        #expect(BoardDecision.verified(changed, at: date, previous: restored, finished: false).work == changed)
        var unmerged = delivered
        unmerged.canAccept = false
        unmerged.canMerge = true
        let again = BoardDecision.verified(unmerged, at: date, previous: restored, finished: false)
        #expect(again.work == unmerged && again.reviewedDelivery == nil)
    }

    @Test(arguments: [WorkSnapshot.Status.blocked, .unverified])
    func githubOutagePreservesButCannotConsumeMergeReceipt(_ status: WorkSnapshot.Status) {
        var pr = WorkSnapshot(sessionID: "s", status: .waiting, reason: "Pending CI", source: .pullRequest,
                                   head: "abc", number: 21, viewer: "owner", deliveryID: "original")
        let pending = BoardDecision.verified(pr, at: date, previous: nil, finished: true)
        let outage = WorkSnapshot(sessionID: "s", status: status, reason: "Offline", source: .pullRequest,
                                      head: "abc", deliveryID: "no-pr-identity")
        let blocked = BoardDecision.verified(outage, at: date, previous: pending, finished: false)
        #expect(blocked.work == outage && blocked.reviewedDelivery == "original")
        var changed = pr
        changed.deliveryID = "other-viewer"
        #expect(BoardDecision.verified(changed, at: date, previous: blocked, finished: false).reviewedDelivery == nil)
        pr.status = .review
        pr.canAccept = true
        #expect(BoardDecision.verified(pr, at: date, previous: blocked, finished: false).work?.status == .done)
        #expect(BoardDecision.verified(pr, at: date, previous: blocked.awaitingRecheck(), finished: false).work == pr)
    }

    @Test func sidebarKeepsUnreadSeparateFromReview() {
        func row(_ id: String, _ status: WorkSnapshot.Status, unread: Bool) -> SidebarGrouping.Candidate<String> {
            .init(id: id, key: id, isDraft: false, isStarred: false, activity: .idle,
                  workStatus: status, isUnread: unread, waitingSince: nil, finishedAt: date,
                  runningSince: nil, recencyDate: date)
        }
        let candidates = [row("a", .done, unread: true), row("b", .review, unread: false), row("c", .waiting, unread: true),
                          row("d", .unverified, unread: true)]
        let folder = SidebarGrouping.sections(candidates)
        #expect(folder.first(where: { $0.kind == .needsYou })?.ids == ["b"])
        let sections = SidebarGrouping.flatSections(candidates)
        #expect(sections.first(where: { $0.kind == .needsYou })?.ids == ["b"])
        #expect(sections.first(where: { $0.kind == .unread })?.ids == ["a", "c", "d"])
    }

    @Test func preSessionSnapshotCannotAutoComplete() {
        let preSession = BoardSessionSnapshot(
            sessionID: "", paneID: UUID(), title: "Launching task", activity: .idle,
            failureReason: nil, isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil,
            updatedDate: date
        )
        #expect(!preSession.canAutoComplete)
        let decision = BoardDecision(sessionID: "", date: date, reason: "", work: work(.review, id: ""))
        #expect(decision.currentWork(for: preSession) == nil)
        #expect(!WorkMonitor().due(preSession, now: date, changed: true))
        #expect(session().canAutoComplete)
    }
}
