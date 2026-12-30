import Foundation
import Testing
@testable import Pcode

/// Which quiet sessions Tidy Up and auto-done take, and which they hold back.
struct TidyUpTests {
    private struct Case: Decodable {
        let text: String
        let asks: Bool
    }

    private let now = Date()

    private func info(_ id: String, days: Double, turns: Int = 2) throws -> SessionInfo {
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-days * 86_400))
        return try JSONDecoder().decode(SessionInfo.self, from: Data(
            #"{"id":"\#(id)","workspace":"/tmp/tidy","updated":"\#(stamp)","turns":\#(turns),"status":"complete"}"#.utf8))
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
            return ReviewItem(project: "/tmp/tidy", title: "", snapshot: snapshot, checkedAt: now)
        }
        var facts = SidebarRowFacts(
            unseenIDs: ["unread"],
            reviewItems: [
                "waiting": work("waiting", .waiting, "Waiting for GitHub checks"),
                "open": work("open", .done, "", pr: "OPEN"), "merged": work("merged", .done, "", pr: "MERGED"),
            ],
            doneAfterDays: 3, asking: ["asks", "marked"])
        facts.doneMarks = ["marked": DoneMark(done: true, at: now, turns: 2)]
        func isDone(_ id: String) throws -> Bool {
            facts.isDone(.recent(try info(id, days: 9)), activity: .idle, isPinned: false, now: now)
        }
        #expect(try isDone("plain") && isDone("merged"))
        for id in ["unread", "waiting", "open", "asks"] { #expect(try !isDone(id)) }
        // The user's own mark wins.
        #expect(try isDone("marked"))
        #expect(facts.hold(for: .recent(try info("waiting", days: 9))) == "Waiting for GitHub checks")
        #expect(facts.hold(for: .recent(try info("open", days: 9))) == "Pull request is open")
        #expect(facts.openWork("open", now: now.addingTimeInterval(15 * 86_400)) == nil)
        // Known from before launch, until it is checked again.
        facts.savedOpenWork = ["plain": "Checks pending", "merged": "Pull request is open"]
        #expect(try !isDone("plain") && isDone("merged"))
    }

    @Test @MainActor func readingAnOldReplyStartsTheWaitAgain() throws {
        let scratch = ScratchDefaults("tidy-read")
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

    @Test @MainActor func turningAutoDoneOffDoesNotTakeWhatWasHeld() throws {
        let scratch = ScratchDefaults("tidy-off")
        defer { scratch.remove() }
        let store = HistoryStore(defaults: scratch.defaults)
        let saved = [try info("plain", days: 9), try info("open", days: 9)]
        store.accept(.init(
            listed: saved, archived: [], hosted: [], lockedRunning: [], stoppedEntries: [:], attention: [:], gone: []))
        store.setAutoDone(true)
        #expect(store.doneAfterDays == SessionDone.tidyDays && store.doneMarks.isEmpty)
        store.openWork = ["open": "Pull request is open"]
        store.setAutoDone(false)
        #expect(store.doneAfterDays == 0 && Array(store.doneMarks.keys) == ["plain"])
        #expect(HistoryStore(defaults: scratch.defaults).openWork == store.openWork)
        // The days chosen in Settings come back with it.
        store.doneAfterDays = 14
        store.setAutoDone(false)
        store.setAutoDone(true)
        #expect(store.doneAfterDays == 14)
    }
}
