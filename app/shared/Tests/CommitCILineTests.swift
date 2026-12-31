import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// What both apps say of CI on a session's pushed commit.
struct CommitCILineTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func ci(_ state: String, endedAgo: TimeInterval? = 60, now: Date = now, failing: [String] = []) throws -> CommitCI {
        let ended = endedAgo.map { (now - $0).formatted(.iso8601) } ?? ""
        let names = failing.map { "\"\($0)\"" }.joined(separator: ",")
        return try JSONDecoder().decode(CommitCI.self, from: Data(line(state, ended: ended, failing: names).utf8))
    }

    static func line(_ state: String, ended: String = "", failing: String = "") -> String {
        """
        {"sha": "dc34fc700bfb358e491c7cf9ea8d7065c5dd64e8", "state": "\(state)", "passed": 2, \
        "running": \(ended.isEmpty ? 2 : 0), "cancelled": 0, "failed": \(failing.isEmpty ? 0 : 3), "total": 4, \
        "failing": [\(failing)], "failingURL": "https://github.com/a/b/actions/runs/1", \
        "url": "https://github.com/a/b/commit/dc34fc7/checks", "finishedAt": "\(ended)"}
        """
    }

    @Test func onlyWhatIsRecentOrBrokenIsNews() throws {
        #expect(try Self.ci("running", endedAgo: nil).isNews(now: Self.now))
        #expect(try Self.ci("passed").isNews(now: Self.now))
        #expect(try !Self.ci("passed", endedAgo: 3600).isNews(now: Self.now))
        #expect(try Self.ci("failed", endedAgo: 3600).isNews(now: Self.now))
        #expect(try !Self.ci("failed", endedAgo: 90_000).isNews(now: Self.now))
    }

    @Test func itSaysWhatFailedAndLinksToIt() throws {
        let failed = try Self.ci("failed", endedAgo: nil, failing: ["ci / test"])
        #expect(failed.title == "CI failed on dc34fc7")
        #expect(failed.detail == "ci / test and 2 more · 2 still running")
        #expect(failed.link.path == "/a/b/actions/runs/1")
        let running = try Self.ci("running", endedAgo: nil)
        #expect(running.detail == "2 of 4 done" && running.link.path.hasSuffix("/checks"))
    }

    @Test func aLineStaysUntilTheNextTurn() throws {
        let passed = try Self.ci("passed")
        #expect(CommitCI.line(after: nil, passed, isRunning: false, now: Self.now) == passed)
        // Old news by now, or nothing is known of a newer push: the answer above is being read.
        #expect(CommitCI.line(after: passed, passed, isRunning: false, now: Self.now + 7200) == passed)
        #expect(CommitCI.line(after: passed, nil, isRunning: false, now: Self.now) == passed)
        #expect(CommitCI.line(after: passed, passed, isRunning: true, now: Self.now) == nil)
        #expect(CommitCI.line(after: nil, passed, isRunning: false, now: Self.now + 7200) == nil)
    }
}
