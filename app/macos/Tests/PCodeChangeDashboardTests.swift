import Foundation
import Testing
@testable import Ghostty

@Suite
struct PCodeChangeDashboardTests {
    private func item(_ change: String, _ status: PCodeWorkSnapshot.Status, session: String = "session42",
                      repo: String? = nil, tracked: String? = nil, time: TimeInterval = 1) -> PCodeReviewItem {
        let snapshot = PCodeWorkSnapshot(
            sessionID: session, status: status, reason: "Policy", source: repo == nil ? .local : .pullRequest,
            branch: "test-topic", url: repo.map { "https://github.com/\($0)/pull/15" } ?? "",
            number: repo == nil ? 0 : 15, title: "Change title", changeID: change, workItemID: tracked,
            paths: ["Sources/Views/Window.swift"])
        return PCodeReviewItem(project: "/example/ui", title: "Session title", snapshot: snapshot,
                               checkedAt: Date(timeIntervalSince1970: time))
    }

    @Test func groupsChangesWithoutCollapsingEarlierDeliveriesInOneSession() {
        let first = item("1", .done)
        let second = item("2", .done, time: 2)
        let review = item("3", .review)
        let blocked = item("4", .blocked)
        let waiting = item("5", .waiting)
        let quiet = item("6", .unverified)
        let items = [first, second, review, blocked, waiting, quiet, first]
        let dashboard = PCodeChangeDashboard(items: items, query: "")
        #expect(dashboard[.delivered] == [second, first])
        #expect(dashboard[.review] == [review])
        #expect(dashboard[.intervention] == [blocked])
        #expect(dashboard[.waiting] == [waiting])
        #expect(dashboard[.unverified] == [quiet])
        for term in ["session42", "session title", "example/ui", " CHANGE TITLE ", "views/window", "test-topic", "Delivered"] {
            #expect(PCodeChangeDashboard(items: items, query: term)[.delivered] == [second, first])
        }
        #expect(PCodeChangeDashboard(items: items, query: "nothing")[.delivered].isEmpty)
    }

    @Test func samePullRequestUsesOneRowButOtherReposAndLocalChangesStayDistinct() {
        let review = item("a", .review, repo: "Org/Repo")
        let duplicate = item("b", .review, session: "other", repo: "org/repo")
        let receipt = item("c", .done, repo: "org/repo", time: 2)
        let unrelated = item("d", .blocked, repo: "org/elsewhere")
        let local = item("e", .review)
        let items = [review, duplicate, receipt, unrelated, local, local]
        let dashboard = PCodeChangeDashboard(items: items, query: "org/repo#15")
        #expect(dashboard[.review].count == 1)
        #expect(dashboard[.delivered].isEmpty)
        let inbox = PCodeInboxProjection(history: [], resolved: [], persisted: [:], queue: items)
        #expect(inbox.work == [review, unrelated, local])
        #expect(inbox.count == 3)
    }

    @Test func humanAndTrackedRequestsPreemptOnlyTheirMatchingWork() {
        let question = PCodeSessionAttention(id: "q", sessionID: "another", kind: "question", message: "Why?")
        let request = PCodeTrackedWorkItem(
            id: "task", sessionID: "session42", workType: "test", title: "Review", state: "", status: .needsInput,
            summary: "", nextStep: "", question: "Which?", updatedAt: "", wakeEvent: "", wakeToken: "",
            actions: [], artifacts: [], board: true, inbox: true, revision: 1)
        let remaining = item("a", .blocked)
        let items = [remaining, item("b", .review, repo: "org/repo", tracked: "task"),
                     item("c", .review, session: "another"), item("d", .review, session: "alias", repo: "org/repo")]
        let inbox = PCodeInboxProjection(history: [question], resolved: [], persisted: [:], queue: items,
                                         trackedRequests: [request])
        #expect(inbox.count == 3)
        #expect(inbox.work == [remaining])
        #expect(inbox.requests == [question])
        #expect(inbox.trackedRequests == [request])
    }
}
