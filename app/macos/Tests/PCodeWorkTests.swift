import Foundation
import Testing
@testable import Pcode

@Suite
struct PCodeWorkTests {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func session(_ activity: PCodeSessionPane.Activity = .idle, unread: Bool = false,
                         pending: Int = 0, attention: PCodeSessionAttention? = nil,
                         later: Bool = false) -> PCodeBoardSessionSnapshot {
        PCodeBoardSessionSnapshot(
            sessionID: "s", paneID: nil, title: "Change", activity: activity,
            failureReason: nil, isUnread: unread, isOpenPane: false, isHosted: false,
            worktreeName: "topic", planCompleted: 0, planTotal: pending, planHeadline: nil,
            updatedDate: later ? date.addingTimeInterval(1) : date, attention: attention
        )
    }

    private func work(_ status: PCodeWorkSnapshot.Status, id: String = "s") -> PCodeWorkSnapshot {
        PCodeWorkSnapshot(sessionID: id, status: status, reason: "Reason", source: .local, head: "123")
    }

    @Test func legacyPolicyAndOverrides() throws {
        let legacy = #"{"requirement":"pushed","baseline":"stable","requirePush":false,"requireCI":true,"readOnly":false}"#
        var policy = try JSONDecoder().decode(PCodeCompletionPolicy.self, from: Data(legacy.utf8))
        #expect(policy.mode(for: "s") == .automatic)
        #expect(policy.requirement == .pushed && policy.requireCI && !policy.readOnly)
        policy.review = .pullRequest
        policy.overrides = ["s": .automatic, "other": .local]
        let data = try JSONEncoder().encode(policy)
        let restored = try JSONDecoder().decode(PCodeCompletionPolicy.self, from: data)
        #expect(restored.mode(for: "s") == .automatic)
        #expect(restored.mode(for: "other") == .local)
        #expect(restored.mode(for: "third") == .pullRequest)
        policy.overrides?["other"] = .pullRequest
        #expect(policy.effective(for: "s") == restored.effective(for: "s"))
        #expect(policy.effective(for: "other") != restored.effective(for: "other"))
    }

    @Test func nativeWireSnapshotAndLinks() throws {
        let json = #"{"sessionID":"s","status":"review","reason":"Ready","source":"pullRequest","branch":"patch","base":"main","head":"123","baseOID":"456","revision":"r","url":"https://github.com/example/project/pull/42","number":42,"title":"Update","checks":"SUCCESS","reviews":"APPROVED","canMerge":true,"canAccept":false}"#
        var snapshot = try JSONDecoder().decode(PCodeWorkSnapshot.self, from: Data(json.utf8))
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
        let item = PCodeReviewItem(project: "/repo", title: "Change", snapshot: work(.blocked), checkedAt: date)
        func card(_ session: PCodeBoardSessionSnapshot, _ column: PCodeTaskColumn = .needsYou) -> PCodeBoardCard {
            PCodeBoardCard(id: "session:s", task: nil, session: session, column: column, title: "Change",
                           blockerIDs: [], blockerTitles: [], needsYouReason: nil, worktreeName: nil,
                           planLabel: nil, planHeadline: nil, updatedDate: date)
        }
        #expect(card(session()).canMarkDone(item))
        #expect(!card(session(.running)).canMarkDone(item))
        #expect(!card(session(pending: 1)).canMarkDone(item))
        #expect(!card(session(), .done).canMarkDone(item))
        let other = PCodeReviewItem(project: "/repo", title: "Other", snapshot: work(.blocked, id: "t"), checkedAt: date)
        #expect(!card(session()).canMarkDone(other))
    }

    @Test func unverifiedSessionIsSearchableAndRecheckedWithoutAskingForReview() throws {
        let raw = #"{"sessionID":"s","status":"unverified","reason":"Evidence unavailable","source":"session","branch":"","base":"","head":"","baseOID":"","revision":"","url":"","number":0,"title":"","checks":"","reviews":"","canMerge":false,"canAccept":false}"#
        let row = try JSONDecoder().decode(PCodeWorkSnapshot.self, from: Data(raw.utf8))
        let item = PCodeReviewItem(project: "/repo", title: "Run", snapshot: row, checkedAt: date)
        #expect(item.matchesSessionWork(""))
        #expect(item.matchesSessionWork("unverified"))
        #expect(item.matchesSessionWork("evidence"))
        #expect(!item.matchesSessionWork("blocked"))
        #expect(PCodeInboxProjection(history: [], resolved: [], persisted: [:], queue: [item]).count == 0)

        let cached = PCodeBoardDecision.verified(work(.blocked), at: date, previous: nil, finished: false)
        let monitor = PCodeWorkMonitor()
        #expect(monitor.due(session(), now: date, changed: false))
        let refreshed = PCodeBoardDecision.verified(row, at: date, previous: cached, finished: false)
        #expect(refreshed.currentWork(for: session()) == row && refreshed.reason.isEmpty)
        monitor.checked["s"] = date
        #expect(!monitor.due(session(), now: date, changed: false))
        #expect(monitor.due(session(), now: date.addingTimeInterval(60), changed: false))
    }

    @Test func runningEditsSupersedeReviewUntilTheSameSessionsNewDecision() {
        for status in [PCodeWorkSnapshot.Status.waiting, .unverified, .review, .blocked, .done] {
            let row = PCodeWorkSnapshot(sessionID: "s", status: status, reason: "PR status", source: .pullRequest, number: 42)
            let decision = PCodeBoardDecision(sessionID: "s", date: date, reason: row.reason, work: row)
            #expect(decision.currentWork(for: session(.running)) == nil)
            #expect(decision.currentWork(for: session(.waiting)) == nil)
            #expect(decision.currentWork(for: session(later: true)) == nil)
            #expect(decision.currentWork(for: session()) == row)
            #expect(row.status.needsAction == (status == .review || status == .blocked))
        }
    }

    @Test func oneDecisionPerSessionIncludingPersistedQuestions() {
        let current = PCodeSessionAttention(id: "q", sessionID: "s", kind: "question", message: "Which?")
        let stale = PCodeSessionAttention(id: "old", sessionID: "s", kind: "failed", message: "Old turn")
        let done = PCodeSessionAttention(id: "end", sessionID: "other", kind: "completed", message: "Done")
        let queue = [work(.review), work(.blocked, id: "b"), work(.waiting, id: "w"), work(.done, id: "d")].map {
            PCodeReviewItem(project: "/repo", title: "Run", snapshot: $0, checkedAt: date)
        }
        let inbox = PCodeInboxProjection(history: [stale, done], resolved: [], persisted: ["s": current], queue: queue)
        #expect(inbox.count == 2)
        #expect(inbox.requests == [current])
        #expect(inbox.work.map(\.id) == ["b"])
        let after = PCodeInboxProjection(history: [current, done], resolved: ["q"], persisted: [:], queue: queue)
        #expect(after.requests.isEmpty)
        #expect(after.work.map(\.id) == ["s", "b"])
    }

    @Test func pendingVerificationAndDoneDoNotRequireAHumanEvenWhenUnread() throws {
        for linked in [true, false] {
            for status in [PCodeWorkSnapshot.Status.waiting, .unverified, .done, .blocked, .review] {
                let key = linked ? "task:linked01" : "session:s"
                let decision = PCodeBoardDecision(sessionID: "s", date: date, reason: status == .done ? "Merged" : "", work: work(status))
                let persisted = try JSONDecoder().decode(PCodeBoardDecision.self, from: JSONEncoder().encode(decision))
                let tasks = linked ? [PCodeTask(id: "linked01", title: "Task", done: status == .done, sessionID: "s")] : []
                for unread in [true, false] {
                    let board = PCodeTaskBoard.buildColumns(tasks: tasks, sessions: [session(unread: unread)], decisions: [key: persisted])
                    let expected: PCodeTaskColumn = status == .done ? .done : (status == .waiting || status == .unverified ? .running : .needsYou)
                    #expect(board[expected]?.map(\.id) == [key])
                    #expect(board[.needsYou]?.count == (status.needsAction ? 1 : 0))
                }
                let question = PCodeSessionAttention(id: "q", sessionID: "s", kind: "blocked", message: "Needs help")
                for stale in [session(.failed), session(.waiting), session(pending: 1), session(attention: question), session(later: true)] {
                    #expect(persisted.currentWork(for: stale) == nil)
                    let board = PCodeTaskBoard.buildColumns(tasks: tasks, sessions: [stale], decisions: [key: persisted])
                    #expect(board[.done]?.isEmpty == true)
                    #expect(board[.running]?.isEmpty == true)
                }
            }
        }
    }

    @Test func policyRecheckKeepsClosedReadSessionDiscoverableEvenIfFirstProbeFails() throws {
        let pending = PCodeBoardDecision(sessionID: "s", date: date, reason: "", work: work(.review),
                                         reviewedDelivery: "old-policy")
        let key = "session:s"
        let oldCard = try #require(PCodeTaskBoard.buildColumns(tasks: [], sessions: [session()],
                                                               decisions: [key: pending])[.needsYou]?.first)
        let data = try JSONEncoder().encode(pending.awaitingRecheck())
        let retry = try JSONDecoder().decode(PCodeBoardDecision.self, from: data)
        #expect(retry.currentWork(for: session()) == nil && retry.reviewedDelivery == nil)
        #expect(retry.work?.status == .manual && retry.reason.isEmpty)
        let board = PCodeTaskBoard.buildColumns(tasks: [], sessions: [session()], decisions: [key: retry])
        let stillEligible = try #require(board[.needsYou]?.first)
        #expect(oldCard.canApplyProbe(to: stillEligible))
        let verified = PCodeBoardDecision.verified(work(.done), at: date, previous: retry, finished: false)
        let refreshed = PCodeTaskBoard.buildColumns(tasks: [], sessions: [session()], decisions: [key: verified])
        #expect(refreshed[.done]?.first?.id == key)
    }

    @Test func backgroundProbeIgnoresReadStateButNotNewWork() throws {
        let linked = PCodeTask(id: "linked01", title: "Task", sessionID: "s")
        func card(_ snapshot: PCodeBoardSessionSnapshot) throws -> PCodeBoardCard {
            try #require(PCodeTaskBoard.buildColumns(tasks: [linked], sessions: [snapshot]).values.flatMap { $0 }.first)
        }
        let original = try card(session(unread: true))
        #expect(try original.canApplyProbe(to: card(session())))
        for next in [session(later: true), session(.running), session(.waiting), session(.failed), session(pending: 1)] {
            #expect(try !original.canApplyProbe(to: card(next)))
        }
        let monitor = PCodeWorkMonitor()
        monitor.checked["s"] = date
        #expect(!monitor.due(session(), now: date, changed: false))
        #expect(monitor.due(session(later: true), now: date, changed: false))
        #expect(monitor.due(session(), now: date, changed: true))
        monitor.processing.insert("s")
        #expect(!monitor.due(session(), now: date, changed: true))
    }

    @Test func onlyUnchangedNoEvidenceSessionsBackOff() {
        let monitor = PCodeWorkMonitor()
        monitor.checked["s"] = date
        #expect(monitor.due(session(), now: date.addingTimeInterval(60), changed: false))
        monitor.noEvidence.insert("s")
        #expect(!monitor.due(session(), now: date.addingTimeInterval(60), changed: false))
        #expect(monitor.due(session(), now: date.addingTimeInterval(300), changed: false))
        #expect(monitor.due(session(later: true), now: date.addingTimeInterval(2), changed: false))
        #expect(monitor.due(session(), now: date, changed: true))
    }

    @Test func aPendingMergeOnlyClearsItsOwnVerifiedAcknowledgement() throws {
        var waiting = work(.waiting)
        waiting.deliveryID = "turn+range+policy"
        let pending = PCodeBoardDecision.verified(waiting, at: date, previous: nil, finished: true)
        let restored = try JSONDecoder().decode(PCodeBoardDecision.self, from: JSONEncoder().encode(pending))
        #expect(restored.reviewedDelivery == waiting.deliveryID && restored.reason.isEmpty)
        var blocked = waiting
        blocked.status = .blocked
        let blockedAgain = PCodeBoardDecision.verified(blocked, at: date, previous: restored, finished: false)
        #expect(blockedAgain.work?.status == .blocked && blockedAgain.reviewedDelivery == waiting.deliveryID)
        var delivered = waiting
        delivered.status = .review
        delivered.canAccept = true
        let done = PCodeBoardDecision.verified(delivered, at: date, previous: blockedAgain, finished: false)
        #expect(done.work?.status == .done && !done.reason.isEmpty && done.work?.canAccept == false)
        #expect(PCodeBoardDecision.verified(delivered, at: date, previous: nil, finished: false).work == delivered)
        var changed = delivered
        changed.deliveryID = "another-policy"
        #expect(PCodeBoardDecision.verified(changed, at: date, previous: restored, finished: false).work == changed)
        var unmerged = delivered
        unmerged.canAccept = false
        unmerged.canMerge = true
        let again = PCodeBoardDecision.verified(unmerged, at: date, previous: restored, finished: false)
        #expect(again.work == unmerged && again.reviewedDelivery == nil)
    }

    @Test(arguments: [PCodeWorkSnapshot.Status.blocked, .unverified])
    func githubOutagePreservesButCannotConsumeMergeReceipt(_ status: PCodeWorkSnapshot.Status) {
        var pr = PCodeWorkSnapshot(sessionID: "s", status: .waiting, reason: "Pending CI", source: .pullRequest,
                                   head: "abc", number: 21, viewer: "owner", deliveryID: "original")
        let pending = PCodeBoardDecision.verified(pr, at: date, previous: nil, finished: true)
        let outage = PCodeWorkSnapshot(sessionID: "s", status: status, reason: "Offline", source: .pullRequest,
                                      head: "abc", deliveryID: "no-pr-identity")
        let blocked = PCodeBoardDecision.verified(outage, at: date, previous: pending, finished: false)
        #expect(blocked.work == outage && blocked.reviewedDelivery == "original")
        var changed = pr
        changed.deliveryID = "other-viewer"
        #expect(PCodeBoardDecision.verified(changed, at: date, previous: blocked, finished: false).reviewedDelivery == nil)
        pr.status = .review
        pr.canAccept = true
        #expect(PCodeBoardDecision.verified(pr, at: date, previous: blocked, finished: false).work?.status == .done)
        #expect(PCodeBoardDecision.verified(pr, at: date, previous: blocked.awaitingRecheck(), finished: false).work == pr)
    }

    @Test func sidebarKeepsUnreadSeparateFromReview() {
        func row(_ id: String, _ status: PCodeWorkSnapshot.Status, unread: Bool) -> PCodeSidebarGrouping.Candidate<String> {
            .init(id: id, key: id, isDraft: false, isStarred: false, activity: .idle,
                  workStatus: status, isUnread: unread, waitingSince: nil, finishedAt: date,
                  runningSince: nil, recencyDate: date)
        }
        let candidates = [row("a", .done, unread: true), row("b", .review, unread: false), row("c", .waiting, unread: true),
                          row("d", .unverified, unread: true)]
        let folder = PCodeSidebarGrouping.sections(candidates)
        #expect(folder.first(where: { $0.kind == .needsYou })?.ids == ["b"])
        let sections = PCodeSidebarGrouping.flatSections(candidates)
        #expect(sections.first(where: { $0.kind == .needsYou })?.ids == ["b"])
        #expect(sections.first(where: { $0.kind == .unread })?.ids == ["a", "c", "d"])
    }

    @Test func preSessionSnapshotCannotAutoComplete() {
        let preSession = PCodeBoardSessionSnapshot(
            sessionID: "", paneID: UUID(), title: "Launching task", activity: .idle,
            failureReason: nil, isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil,
            updatedDate: date
        )
        #expect(!preSession.canAutoComplete)
        let decision = PCodeBoardDecision(sessionID: "", date: date, reason: "", work: work(.review, id: ""))
        #expect(decision.currentWork(for: preSession) == nil)
        #expect(!PCodeWorkMonitor().due(preSession, now: date, changed: true))
        #expect(session().canAutoComplete)
    }
}
