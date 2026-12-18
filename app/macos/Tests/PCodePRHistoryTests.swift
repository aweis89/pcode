import Foundation
import os
import Testing
@testable import Ghostty

@MainActor
struct PCodePRHistoryTests {
    private func session(_ id: String, updated: String = "1", status: String = "complete",
                         extra: String = "", project: String = "/demo") throws -> PCodeSessionInfo {
        let json = """
        {"id":"\(id)","workspace":"\(project)","updated":"\(updated)","turns":2,"status":"\(status)"\(extra)}
        """
        return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
    }

    private func row(_ number: Int = 7, repo: String = "Org/demo", project: String = "/demo") throws -> PCodePastPR? {
        try PCodePastPR(.init(sessionID: "s", project: project, repo: repo, number: number,
                             recordedAt: "2025-01-01T00:00:00.123456+00:00"), session: session("s"))
    }

    @Test func linksUseOnlyValidatedIdentity() throws {
        let valid = try #require(try row())
        #expect(valid.url.absoluteString == "https://github.com/Org/demo/pull/7")
        for repo in ["org/..", "org/.", "org/", "o/r?x", "o/r#x", "o/r/pull/1", "ö/r", "o/%2e"] {
            #expect(try row(repo: repo) == nil)
        }
        #expect(try row(0) == nil)
        #expect(try row(project: "/other") == nil)
        #expect(try row(project: "/demo/")?.project == "/demo")
        var live = PCodeWorkSnapshot(sessionID: "other", status: .review, reason: "", source: .pullRequest,
                                     url: "https://github.com/ORG/Demo/pull/7", number: 7)
        #expect(PCodePastPR.liveID(live) == valid.id)
        live.number = 8
        #expect(PCodePastPR.liveID(live) == nil)
        live.url = "https://github.com/Org/other/pull/8"
        #expect(PCodePastPR.liveID(live) != valid.id)
    }

    @Test func savedLinksAreLocalAndEarliestReceiptWins() async throws {
        let loader = PCodePRHistory(run: { args, directory in
            #expect(args == ["--pr-history", "a", "b"])
            #expect(directory == NSHomeDirectory())
            return (0, """
            {"sessionID":"a","project":"/demo","repo":"Org/demo","number":7,"recordedAt":"2025-01-02T00:00:00Z"}
            {"sessionID":"b","project":"/demo","repo":"org/Demo","number":7,"recordedAt":"2025-01-01T00:00:00Z"}
            {"sessionID":"b","project":"/demo","repo":"Org/demo","number":9,"recordedAt":"2025-01-03T00:00:00Z"}
            {"sessionID":"x","project":"/demo","repo":"org/demo","number":3,"recordedAt":"2025-01-01T00:00:00Z"}
            """)
        }, trusted: { _ in false })
        let history = try [session("a"), session("b"), session("x"), session("running", status: "running"),
                           session("fork", extra: ",\"forked_from\":\"a\""), session("archived", extra: ",\"archived_at\":\"1\"")]
        var rows: [PCodePastPR] = []
        await loader.scan(history, hidden: [], excluded: ["x"]) { rows = $0.rows }
        #expect(rows.map(\.id) == ["org/demo#9", "org/demo#7"])
        #expect(rows.map(\.sessionID) == ["b", "b"])
        await loader.check(rows) { checks in
            #expect(checks.count == 2)
            for check in checks.values {
                guard case .untrusted = check else { Issue.record("Live access without trust"); return }
            }
        }
        await loader.scan(history, hidden: ["/demo"], excluded: []) { #expect($0.rows.isEmpty) }
    }

    @Test func cacheIncludesMissesAndInvalidatesChangesAndRemoval() async throws {
        let loader = PCodePRHistory(run: { args, _ in
            #expect(args.count <= 513)
            return (0, "")
        })
        let history = try (0...512).map { try session("s\($0)") }
        var counts: [Int] = []
        await loader.scan(history, hidden: [], excluded: []) { counts.append($0.remaining) }
        #expect(counts == [513, 1, 0])
        await loader.scan(history, hidden: [], excluded: []) { #expect($0.remaining == 0) }
        counts = []
        await loader.scan([try session("s0", updated: "2")], hidden: [], excluded: []) { counts.append($0.remaining) }
        #expect(counts == [1, 0])
        counts = []
        await loader.scan([history[1]], hidden: [], excluded: []) { counts.append($0.remaining) }
        #expect(counts == [1, 0])
    }

    @Test func unchangedSessionTracksRestoredCheckoutAndChangedOrigin() async throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }
        let config = project.appendingPathComponent(".git/config")
        let history = try [session("a", project: project.path)]
        let loader = PCodePRHistory(run: { _, _ in
            guard (try? String(contentsOf: config, encoding: .utf8)) == "demo" else { return (0, "") }
            return (0, """
            {"sessionID":"a","project":"\(project.path)","repo":"Org/demo","number":7,"recordedAt":"2025-01-02T00:00:00Z"}
            """)
        })
        var rows: [PCodePastPR] = []
        await loader.scan(history, hidden: [], excluded: []) { rows = $0.rows }
        #expect(rows.isEmpty)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("demo".utf8).write(to: config)
        await loader.scan(history, hidden: [], excluded: []) { rows = $0.rows }
        #expect(rows.map(\.number) == [7])
        try Data("different".utf8).write(to: config, options: .atomic)
        await loader.scan(history, hidden: [], excluded: []) { rows = $0.rows }
        #expect(rows.isEmpty)
    }

    @Test func checksAreBoundedAndCancellationDropsInFlightResults() async throws {
        let rows = try (1...51).compactMap { try row($0) }
        let loader = PCodePRHistory(run: { args, _ in
            #expect(args.count <= 53)
            return (1, "")
        }, trusted: { _ in true })
        var sizes: [Int] = []
        await loader.check(rows) { sizes.append($0.count) }
        #expect(sizes == [50, 1])

        let stale = PCodePRHistory(run: { _, _ in
            Issue.record("Launched against a hidden or removed project")
            return (1, "")
        }, trusted: { _ in true })
        await stale.check(rows, current: { false }) { _ in Issue.record("Stale update") }

        let cancelled = PCodePRHistory(run: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return (0, "")
        }, trusted: { _ in true })
        let task = Task {
            await cancelled.check(rows) { _ in Issue.record("Cancelled status update") }
        }
        await task.value
        #expect(task.isCancelled)
    }

    @Test func checksRequireMatchingRepoAndNumberAndCurrentTrust() async throws {
        let rows = try [7, 8].compactMap { try row($0) }
        let run: PCodePRHistory.Run = { args, directory in
            #expect(directory == "/demo")
            #expect(args == ["--pr-history-status", "/demo", "org/demo", "7", "8"])
            return (0, """
            {"repo":"ORG/Demo","number":7,"state":"OPEN","isDraft":true,"title":"Demo","branch":"feature","base":"main"}
            {"repo":"org/other","number":8,"state":"OPEN","isDraft":false,"title":"Wrong","branch":"a","base":"b"}
            {"repo":"org/demo","number":9,"state":"CLOSED","isDraft":false,"title":"Wrong","branch":"a","base":"b"}
            """)
        }
        var results: [PCodePastPR.CheckID: PCodePastPR.Check] = [:]
        let trusted = PCodePRHistory(run: run, trusted: { _ in true })
        await trusted.check(rows) { results = $0 }
        #expect(results.count == 2)
        #expect(results[rows[0].checkID]?.status?.label == "Draft")
        #expect(results[rows[1].checkID]?.status == nil)
        let grant = OSAllocatedUnfairLock(initialState: true)
        let revoked = PCodePRHistory(run: { args, directory in
            grant.withLock { $0 = false }
            return run(args, directory)
        }, trusted: { _ in grant.withLock { $0 } })
        await revoked.check(rows) { results = $0 }
        guard case .untrusted = results[rows[0].checkID] else { Issue.record("Stale result after revocation"); return }
    }
}
