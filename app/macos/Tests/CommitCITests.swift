import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// CI on a session's pushed commit, under its answer and beside its name.
@MainActor struct CommitCITests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func ci(_ state: String, endedAgo: TimeInterval? = 60, now: Date = now, failing: [String] = []) throws -> CommitCI {
        let ended = endedAgo.map { (now - $0).formatted(.iso8601) } ?? ""
        let names = failing.map { "\"\($0)\"" }.joined(separator: ",")
        return try JSONDecoder().decode(CommitCI.self, from: Data(line(state, ended: ended, failing: names).utf8))
    }

    fileprivate nonisolated static func line(_ state: String, ended: String = "", failing: String = "") -> String {
        """
        {"sha": "dc34fc700bfb358e491c7cf9ea8d7065c5dd64e8", "state": "\(state)", "passed": 2, \
        "running": \(ended.isEmpty ? 2 : 0), "cancelled": 0, "failed": \(failing.isEmpty ? 0 : 3), "total": 4, \
        "failing": [\(failing)], "failingURL": "https://github.com/a/b/actions/runs/1", \
        "url": "https://github.com/a/b/commit/dc34fc7/checks", "finishedAt": "\(ended)"}
        """
    }

    @Test func mergedWorkSaysWhatCIDoesWithIt() throws {
        func glance(_ merge: MergeState, _ ci: CommitCI?) -> String? {
            var work = SessionResults.Work()
            work.changes = SessionResults.LocalChanges(fileCount: 1, added: 1, removed: 0, mergeState: merge)
            return WorkGlance(work: work, ci: ci, now: Self.now)?.status?.text
        }
        let merged = MergeState.merged(base: "main", pushed: true)
        #expect(glance(merged, nil) == "Merged")
        #expect(glance(merged, try Self.ci("running", endedAgo: nil)) == "CI running")
        #expect(glance(merged, try Self.ci("failed")) == "CI failed")
        #expect(glance(merged, try Self.ci("passed")) == "Merged")
        // Newer work comes first: that CI isn't about it.
        #expect(glance(.uncommitted(base: "main"), try Self.ci("failed")) == "Uncommitted")
        #expect(glance(.merged(base: "main", pushed: false), try Self.ci("failed")) == "Not pushed")
    }

    @Test func theLineStaysUntilTheNextTurn() throws {
        let watch = WorkWatch()
        let passed = try Self.ci("passed")
        watch.showCI(passed, now: Self.now)
        #expect(watch.ciLine == passed)
        // Old news by now, but the answer above it is being read.
        watch.showCI(passed, now: Self.now + 7200)
        #expect(watch.ciLine == passed)
        // Pushed again, and that has no checks yet: only the status knows of the new commit.
        watch.showCI(nil, now: Self.now + 7200)
        #expect(watch.ciLine == passed && watch.commitCI == nil)
        watch.showCI(passed, isRunning: true, now: Self.now + 7200)
        #expect(watch.ciLine == nil && watch.commitCI == passed)
        watch.showCI(passed, now: Self.now + 7200)
        #expect(watch.ciLine == nil)
    }

    /// Whatever it says, or the answer above it would move.
    @Test func everyStateIsAsTall() throws {
        let long = (1...3).map { "a workflow with a long name / and a job with a longer one \($0)" }
        for (ci, width) in [
            (try Self.ci("running", endedAgo: nil), 600), (try Self.ci("failed", failing: long), 260), (try Self.ci("passed"), 600),
        ] as [(CommitCI, CGFloat)] {
            let host = NSHostingView(rootView: CommitCIRow(ci: ci).frame(width: width))
            #expect(host.fittingSize.height == CommitCIRow.height)
        }
    }

    private func check(commits: [String], unlanded: [String] = []) throws -> CommitCIs.Check {
        let json: [String: Any] = [
            "version": 1, "root": "/r/w", "main": "/r", "base": "main", "head": "", "uncommitted": false, "merged": true,
            "pushed": true, "unlanded": unlanded, "files": [], "commits": commits,
        ]
        let recorded = try JSONDecoder().decode(RecordedChanges.self, from: JSONSerialization.data(withJSONObject: json))
        return try #require(CommitCIs.Check(project: "/r", sessionID: "s1", recorded: recorded))
    }

    @Test func gitHubIsAskedOnlyWhenDueAndAnswersForOneCommit() async throws {
        final class Asked: @unchecked Sendable { var times = 0, answer = CommitCITests.line("running") }
        let asked = Asked()
        let store = CommitCIs(run: { _, _ in asked.times += 1; return (0, asked.answer) }, trusted: { $0 == "/r" })
        let first = try check(commits: ["a"])
        await store.refreshIfDue(first, isActive: true, now: Self.now)
        await store.refreshIfDue(first, isActive: true, now: Self.now + 10)
        #expect(asked.times == 1 && store.entry(for: first)?.ci?.state == .running)
        // Behind another app it is asked about less often, and only while it runs.
        await store.refreshIfDue(first, isActive: false, now: Self.now + 30)
        #expect(asked.times == 1)
        asked.answer = Self.line("passed", ended: "2026-12-28T10:00:00Z")
        await store.refreshIfDue(first, isActive: false, now: Self.now + 70)
        await store.refreshIfDue(first, isActive: false, now: Self.now + 9000)
        #expect(asked.times == 2 && store.entry(for: first)?.ci?.state == .passed)
        // Coming back to the app asks again about what may have moved, not about a pass.
        await store.refreshIfDue(first, isActive: true, prompted: true, now: Self.now + 80)
        #expect(asked.times == 2)
        // Another commit: what is known isn't about it.
        let next = try check(commits: ["a", "b"])
        #expect(store.entry(for: next) == nil)
        asked.answer = ""
        await store.refreshIfDue(next, isActive: true, now: Self.now + 9001)
        #expect(asked.times == 3 && store.entry(for: next)?.ci == nil)
        // Nothing pushed, so it is asked about seldom; pushed with no checks yet, soon.
        await store.refreshIfDue(next, isActive: true, now: Self.now + 9100)
        #expect(asked.times == 3)
        asked.answer = "{\"none\": \"abc\"}"
        await store.refreshIfDue(next, isActive: true, now: Self.now + 9400)
        #expect(asked.times == 4 && store.entry(for: next)?.hasNowhereToAsk == false)
    }

    @Test func aFailedRequestKeepsTheLastAnswerAndAnUntrustedFolderIsNotAsked() async throws {
        final class Status: @unchecked Sendable { var code: Int32 = 0 }
        let status = Status()
        let store = CommitCIs(run: { _, _ in (status.code, status.code == 0 ? CommitCITests.line("running") : "") }, trusted: { _ in true })
        let work = try check(commits: ["a"])
        await store.refreshIfDue(work, isActive: true, now: Self.now)
        status.code = 1
        await store.refreshIfDue(work, isActive: true, now: Self.now + 100)
        #expect(store.entry(for: work)?.ci?.state == .running)
        let untrusted = CommitCIs(run: { _, _ in Issue.record("asked"); return (0, "") }, trusted: { _ in false })
        await untrusted.refreshIfDue(work, isActive: true, now: Self.now)
        #expect(CommitCIs.Check(project: "/r", sessionID: "s1", recorded: nil) == nil)
    }

    @Test func aSessionInASharedCheckoutIsAskedAboutOnceItCommits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = root.appendingPathComponent("s1")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func check() -> CommitCIs.Check? {
            let made = WorkWatch.SharedCommits.load(sessionID: "s1", sessions: root).size
            return CommitCIs.Check(project: "/r", sessionID: "s1", recorded: nil, madeInShared: made)
        }
        #expect(check() == nil)
        let file = session.appendingPathComponent("commits.jsonl")
        try Data("{\"commit\": \"a\"}\n".utf8).write(to: file)
        let committed = try #require(check())
        #expect(check() == committed)
        // A push: the answer that nothing was pushed is out of date.
        try Data("{\"commit\": \"a\"}\n{\"pushed\": 1}\n".utf8).write(to: file)
        #expect(check() != committed)
    }
}
