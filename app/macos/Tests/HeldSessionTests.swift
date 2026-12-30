import Foundation
import Testing
@testable import Pcode

/// What may still need the user, which Mark All Done leaves alone and going quiet doesn't put away.
struct HeldSessionTests {
    private struct Case: Decodable {
        let text: String
        let asks: Bool
    }

    private let now = Date()

    private func info(_ id: String, days: Double, turns: Int = 2) throws -> SessionInfo {
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-days * 86_400))
        return try JSONDecoder().decode(SessionInfo.self, from: Data(
            #"{"id":"\#(id)","workspace":"/tmp/held","updated":"\#(stamp)","turns":\#(turns),"status":"complete"}"#.utf8))
    }

    /// The cases pcode's own version is held to.
    @Test func aClosingQuestionIsToldFromOneInPassing() throws {
        let repo = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let cases = try JSONDecoder().decode(
            [Case].self, from: Data(contentsOf: repo.appendingPathComponent("tests/data/closing_questions.json")))
        #expect(cases.count > 5)
        for item in cases { #expect(ClosingQuestion.ends(item.text) == item.asks, "\(item.text)") }
    }

    @Test func theLastMessageOfASessionSaysWhetherItAsks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("asks-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("s1")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func asks(_ lines: String...) throws -> Bool {
            try Data(lines.joined(separator: "\n").utf8).write(to: folder.appendingPathComponent("transcript.jsonl"))
            return ClosingQuestion.ends(sessionID: "s1", root: root)
        }
        let question = #"{"kind":"Message","markdown":"Shall I?"}"#
        let long = #"{"kind":"Message","markdown":"\#(String(repeating: "x", count: 300_000))"}"#
        #expect(!ClosingQuestion.ends(sessionID: "gone", root: root))
        #expect(try asks(long, question, #"{"kind":"turn_completed"}"#))
        #expect(try !asks(question, #"{"kind":"Message","markdown":"Done."}"#))
        // A `/btw` leaves the question open.
        #expect(try asks(
            question, #"{"kind":"turn_started","run_id":"b","side":{"thread":1}}"#,
            #"{"kind":"Message","run_id":"b","markdown":"It is port 80."}"#))
        #expect(try !asks(#"{"kind":"Message","markdown":"Done."}"#, #"{"kind":"Message","markdown":"Ok?","parent_call_id":"w"}"#))
    }

    @Test func whatMayNeedTheUserIsHeldBack() throws {
        func work(_ id: String, _ status: WorkSnapshot.Status, _ reason: String, pr: String? = nil) -> ReviewItem {
            var snapshot = WorkSnapshot(sessionID: id, status: status, reason: reason)
            snapshot.prState = pr
            return ReviewItem(project: "/tmp/held", title: "", snapshot: snapshot, checkedAt: now)
        }
        var facts = SidebarRowFacts(
            unseenIDs: ["unread"],
            reviewItems: [
                "unsure": work("unsure", .unverified, "No commit could be attributed to this session"),
                "waiting": work("waiting", .waiting, "Waiting for GitHub checks"),
                "open": work("open", .done, "", pr: "OPEN"), "merged": work("merged", .done, "", pr: "MERGED"),
            ],
            doneAfterDays: 3, asking: ["asks", "marked"])
        facts.doneMarks = ["marked": DoneMark(done: true, at: now, turns: 2)]
        func isDone(_ id: String) throws -> Bool {
            facts.isDone(.recent(try info(id, days: 9)), activity: .idle, isPinned: false, now: now)
        }
        #expect(try isDone("plain") && isDone("merged") && isDone("unsure"))
        for id in ["unread", "waiting", "open", "asks"] { #expect(try !isDone(id)) }
        // The user's own mark wins.
        #expect(try isDone("marked"))
        #expect(facts.hold(for: .recent(try info("waiting", days: 9))) == "Waiting for GitHub checks")
        #expect(facts.hold(for: .recent(try info("open", days: 9))) == "Pull request is open")
        #expect(facts.boardWork("open", now: now.addingTimeInterval(15 * 86_400)) == nil)
        // The session's own changes, but for a squash merge that Git can't see.
        facts.unfinished = ["plain": "Not merged into main", "merged": "Not merged into main"]
        #expect(try !isDone("plain") && isDone("merged"))
        // Known from before launch, until it is checked again.
        facts.savedBoardWork = ["later": "Pull request is open", "merged": "Pull request is open"]
        #expect(try !isDone("later") && isDone("merged"))
    }

    @Test func ticksFollowWhatIsKnownUnlessTheUserChose() {
        func offer(held: Set<String>) -> MarkAllDone {
            .init(startsFresh: false, items: ["a", "b", "c"].map {
                .init(id: $0, title: "", project: "", lastUsed: nil, response: nil, hold: held.contains($0) ? "Why" : nil)
            })
        }
        #expect(offer(held: ["a"]).picked([:]) == ["b", "c"])
        #expect(offer(held: ["b"]).picked([:]) == ["a", "c"])
        #expect(offer(held: ["a", "b"]).picked(["a": true, "c": false]) == ["a"])
    }

    @Test @MainActor func readingAnOldReplyStartsTheWaitAgain() throws {
        let scratch = ScratchDefaults("held-read")
        defer { scratch.remove() }
        let store = HistoryStore(defaults: scratch.defaults)
        store.allHistory = [try info("old", days: 9), try info("new", days: 0.1), try info("done", days: 9)]
        store.setDone(true, sessionID: "done")
        store.notesReads = false
        store.noteRead(["old"], now: now)
        #expect(store.doneMarks["old"] == nil)
        store.notesReads = true
        store.noteRead(["old", "new", "done", "gone"], now: now)
        #expect(Set(store.doneMarks.keys) == ["old", "done"])
        let mark = try #require(store.doneMarks["old"])
        #expect(!mark.done && SessionDone.isRecent(mark: mark, lastActivity: nil, now: now, quietDays: 3))
        #expect(store.doneMarks["done"]?.done == true)
    }

    @Test @MainActor func findsQuestionsAndUnfinishedChangesInWhatIsToDo() async throws {
        let scratch = ScratchDefaults("held-find")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)")
        defer {
            scratch.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments
            process.standardOutput = nil
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        try git("init", "-q", "-b", "main")
        try Data("a".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try git("add", "a.txt")
        try git("commit", "-qm", "a")
        try Data("b".utf8).write(to: repo.appendingPathComponent("a.txt"))
        func save(_ id: String, _ file: String, _ text: String) throws {
            let folder = root.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent(file))
        }
        for id in ["asks", "done"] { try save(id, "transcript.jsonl", #"{"kind":"Message","markdown":"Shall I?"}"#) }
        try save("changed", "changes.json", """
            {"version":1,"root":"\(repo.path)","main":"\(repo.path)","base":"main","head":"","uncommitted":true,
             "merged":false,"pushed":null,"unlanded":[],"commits":[],
             "files":[{"path":"a.txt","names":[],"kind":"modified","added":1,"removed":1}]}
            """)
        let store = HistoryStore(defaults: scratch.defaults)
        store.accept(.init(
            listed: try ["asks", "done", "changed", "plain"].map { try info($0, days: 1) }, archived: [], hosted: [],
            lockedRunning: [], stoppedEntries: [:], attention: [:], gone: []))
        store.setDone(true, sessionID: "done")
        func find(fresh: Bool = false) async {
            await withCheckedContinuation { done in store.findHolds(root: root, fresh: fresh) { done.resume() } }
        }
        await find()
        #expect(store.asking == ["asks"])
        #expect(store.unfinished == ["changed": "Has uncommitted changes"])
        #expect(HistoryStore(defaults: scratch.defaults).unfinished == store.unfinished)
        // Git can't say: the record's word stands.
        let config = repo.appendingPathComponent(".git/HEAD"), head = try Data(contentsOf: config)
        try Data("broken".utf8).write(to: config)
        await find(fresh: true)
        #expect(store.unfinished == ["changed": "Has uncommitted changes"])
        try head.write(to: config)
        // Committed since: known once Git is asked again.
        try git("commit", "-qam", "b")
        await find()
        #expect(store.unfinished.keys.contains("changed"))
        await find(fresh: true)
        #expect(store.unfinished.isEmpty)
    }

    @Test @MainActor func turningTheQuietRuleOffDoesNotTakeWhatWasHeld() throws {
        let scratch = ScratchDefaults("held-off")
        defer { scratch.remove() }
        let store = HistoryStore(defaults: scratch.defaults)
        let saved = [try info("plain", days: 9), try info("open", days: 9)]
        store.accept(.init(
            listed: saved, archived: [], hosted: [], lockedRunning: [], stoppedEntries: [:], attention: [:], gone: []))
        store.doneAfterDays = 3
        #expect(store.doneMarks.isEmpty)
        store.boardWork = ["open": "Pull request is open"]
        store.doneAfterDays = 0
        #expect(Array(store.doneMarks.keys) == ["plain"])
        #expect(HistoryStore(defaults: scratch.defaults).boardWork == store.boardWork)
    }
}
