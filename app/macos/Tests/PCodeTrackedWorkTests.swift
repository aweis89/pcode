import Foundation
import Testing
@testable import Ghostty

@Suite
struct PCodeTrackedWorkTests {
    private final class Anchor {}

    private func data() throws -> Data {
        let url = try #require(Bundle(for: Anchor.self).url(forResource: "work_items", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func fixture() throws -> [PCodeTrackedWorkItem] {
        try JSONDecoder().decode([PCodeTrackedWorkItem].self, from: data())
    }

    @Test func sharedSnapshotAndInboxDecisions() throws {
        let items = try fixture()
        let index = PCodeTrackedWorkIndex(["repo": items, "worktree": items])
        #expect(index.inbox.map(\.id) == ["done3", "wait2", "decision1"])
        #expect(index.requests.map(\.id) == ["decision1"])
        #expect(index.bySession["session1"]?.map(\.state) == ["Needs you", "Waiting"])
        #expect(index.board["repo"]?["session2"] == nil)
        #expect(index.bySession["session2"]?.first?.status == .done)
        let first = try #require(index.requests.first)
        #expect(first.actions == ["Local", "Remote"])
        #expect(first.matches("findings"))
        #expect(first.artifacts.first?.link == nil)
        #expect(items[1].nextStep == "Check CI for the current revision")
        #expect(items[1].wakeEvent == "checks-complete")
        let extra = String(decoding: try data(), as: UTF8.self).replacingOccurrences(of: "decision1", with: "decision2")
        let second = try JSONDecoder().decode([PCodeTrackedWorkItem].self, from: Data(extra.utf8))[0]
        var hidden = first
        hidden.inbox = false
        let filtered = PCodeTrackedWorkIndex(["repo": [hidden, second]])
        #expect(filtered.requests == [second])
        #expect(filtered.board["repo"]?["session1"]?.count == 2)
        let both = PCodeTrackedWorkIndex(["repo": items + [second]])
        let inbox = PCodeInboxProjection(history: [], resolved: [], persisted: [:], queue: [], trackedRequests: both.requests)
        #expect(inbox.count == 2)
        #expect(Set(inbox.trackedRequests.map(\.id)) == ["decision1", "decision2"])

        var other = second
        other.inbox = false
        let boardOnly = PCodeTrackedWorkIndex(["repo": [hidden, other]])
        #expect(boardOnly.inbox.isEmpty)
        let visible = try #require(boardOnly.board["repo"]?["session1"])
        let result = try card(visible, linked: false)
        #expect(result.trackedWork.map(\.id) == ["decision1", "decision2"])
    }

    @Test func sessionResultsIncludePrivateAndFinishedWorkWithoutLeakingBetweenSessions() throws {
        let items = try fixture()
        var privateResult = items[2]
        privateResult.inbox = false
        privateResult.board = false
        let index = PCodeTrackedWorkIndex(["repo": [items[0], privateResult]])
        #expect(index.bySession["session2"] == [privateResult])
        #expect(index.bySession["session1"] == [items[0]])
        #expect(index.board["repo"]?["session2"] == nil)
        #expect(index.inbox == [items[0]])
    }

    @Test func artifactLinksRequireAWebOrigin() {
        for value in ["file:///etc/passwd", "javascript:alert(1)", "https://user@example.org", "https:///path", "/path"] {
            #expect(PCodeTrackedWorkItem.Artifact(kind: "link", value: value, label: "Open").link == nil)
        }
        let web = PCodeTrackedWorkItem.Artifact(kind: "url", value: "https://example.org/result", label: "Result")
        #expect(web.link?.host == "example.org")
    }

    private func card(_ items: [PCodeTrackedWorkItem], linked: Bool, done: Bool = false,
                      activity: PCodeSessionPane.Activity = .idle, decision: PCodeBoardDecision? = nil,
                      policy: PCodeCompletionPolicy = .init()) throws -> PCodeBoardCard {
        let snapshot = PCodeBoardSessionSnapshot(
            sessionID: "session1", paneID: nil, title: "Session", activity: activity, failureReason: nil,
            isUnread: false, isOpenPane: false, isHosted: false, worktreeName: nil, planCompleted: 0,
            planTotal: 0, planHeadline: nil, updatedDate: .distantPast
        )
        let tasks = linked ? [PCodeTask(id: "linked01", title: "Task", done: done, sessionID: "session1")] : []
        let key = linked ? "task:linked01" : "session:session1"
        let columns = PCodeTaskBoard.buildColumns(tasks: tasks, sessions: [snapshot],
            decisions: decision.map { [key: $0] } ?? [:], trackedWork: ["session1": items], policy: policy)
        let cards = columns.values.flatMap { $0 }
        #expect(cards.count == 1)
        let result = try #require(cards.first)
        #expect(result.id == key)
        #expect(columns[result.column]?.first == result)
        return result
    }

    @Test(arguments: [false, true]) func settledReadSessionKeepsOneCard(linked: Bool) throws {
        let items = Array(try fixture().prefix(2))
        let mixed = try card(items, linked: linked)
        #expect(mixed.column == .needsYou)
        #expect(mixed.needsYouReason == .attention(kind: "question", message: items[0].question))
        #expect(mixed.trackedWork == items)
        let receipt = PCodeBoardDecision.verified(.init(sessionID: "session1", status: .done, reason: "Merged"),
                                                   at: Date(), previous: nil, finished: true)
        let waiting = try card([items[1]], linked: linked, done: true, decision: receipt)
        #expect(waiting.column == .running)
        #expect(waiting.completionReason == nil)
        #expect(waiting.hasOutstandingWork)
        let pending = try card([items[1]], linked: linked)
        #expect(pending.column == .running)
        #expect(mixed.canApplyProbe(to: pending))
    }

    @Test(arguments: [false, true]) func reportIsNotAnApproval(linked: Bool) throws {
        var item = try fixture()[1]
        item.status = .done
        let report = try card([item], linked: linked)
        #expect(report.column == .done)
        #expect(report.agentReportedDone && report.allowsProbe)
        #expect(report.task?.done != true)
        let reopened = PCodeBoardDecision(sessionID: "session1", date: Date(), reason: "")
        let review = PCodeBoardDecision.verified(.init(sessionID: "session1", status: .review, reason: "Review"),
                                                 at: Date(), previous: nil, finished: false)
        #expect(try card([item], linked: linked, decision: reopened).column == .needsYou)
        #expect(try card([item], linked: linked, decision: review).column == .needsYou)
        #expect(try card([item], linked: linked, activity: .failed).column == .needsYou)
        #expect(try card([item], linked: linked, activity: .waiting).column == .needsYou)
        #expect(try card([item], linked: linked, policy: .init(requirement: .manual)).column == .needsYou)
        #expect(try card([item], linked: linked, policy: .init(review: .local)).column == .needsYou)
    }

    @Test func humanReviewSurvivesAnIndependentOutcomeAndReconcilesOnCompletion() throws {
        var item = try fixture()[1]
        item.status = .done
        let review = PCodeBoardDecision.verified(.init(sessionID: "session1", status: .review, reason: "Review"),
                                                 at: Date(), previous: nil, finished: false)
        let original = try card([item], linked: true, decision: review)
        item.status = .waiting
        let current = try card([item], linked: true, decision: review)
        #expect(original.canApplyProbe(to: current))
        let merged = PCodeWorkSnapshot(sessionID: "session1", status: .done, reason: "Merged", source: .local,
                                       deliveryID: "reviewed-change")
        let receipt = PCodeBoardDecision.verified(merged, at: Date(), previous: review, finished: true)
        #expect(receipt.currentWork(for: current.session) == merged)
        let pending = PCodeTrackedWorkIndex(["repo": [item]])
        #expect(current.taskToComplete(after: receipt, index: pending, project: "repo") == nil)

        item.status = .done
        let finished = PCodeTrackedWorkIndex(["repo": [item]])
        let delivered = try card([item], linked: true, decision: receipt)
        #expect(delivered.column == .done && !delivered.allowsProbe)
        let task = try #require(delivered.taskToComplete(after: receipt, index: finished, project: "repo"))
        #expect(task.id == "linked01")
        #expect(!task.done)
        let report = try card([item], linked: true)
        #expect(report.agentReportedDone)
        #expect(report.taskToComplete(after: review, index: finished, project: "repo") == nil)
        let failed = try card([item], linked: true, activity: .failed, decision: receipt)
        #expect(!original.canApplyProbe(to: failed))
        #expect(failed.taskToComplete(after: receipt, index: finished, project: "repo") == nil)
    }

    @Test func reviewDoesNotDependOnTrackedWorkBeingAvailable() throws {
        let receipt = PCodeBoardDecision.verified(.init(sessionID: "session1", status: .done, reason: "Merged"),
                                                  at: Date(), previous: nil, finished: true)
        let original = try card([], linked: true)
        let current = try card([], linked: true, decision: receipt)
        #expect(original.allowsProbe && original.canApplyProbe(to: current))
        #expect(current.taskToComplete(after: receipt, index: .init(), project: "repo") == nil)
        let noItems = PCodeTrackedWorkIndex(["repo": []])
        #expect(current.taskToComplete(after: receipt, index: noItems, project: "repo")?.id == "linked01")
    }

    @MainActor @Test func watcherSeesAtomicReplacements() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = tmp.appendingPathComponent("repo").path
        let root = tmp.appendingPathComponent("tasks")
        let directory = PCodeTaskStore.projectDirectory(for: project, root: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = directory.appendingPathComponent("work-items.json")
        try data().write(to: file, options: .atomic)
        let watcher = PCodeTrackedWorkWatcher(root: root)
        watcher.setProjects([project])
        let key = PCodeWorkspace.normalizePath(project)
        for expected in [3, 0] {
            if expected == 0 { try Data("[]".utf8).write(to: file, options: .atomic) }
            let deadline = Date().addingTimeInterval(8)
            while watcher.itemsByProject[key]?.count != expected, Date() < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            #expect(watcher.itemsByProject[key]?.count == expected)
        }
    }
}
