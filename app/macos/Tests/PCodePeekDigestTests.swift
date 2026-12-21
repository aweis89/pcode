import Foundation
import Testing
@testable import Pcode

/// The quick read behind a closed session's Peek: every question and the latest answer.
struct PCodePeekDigestTests {
    /// Journal lines as pcode writes them (`"kind": "..."` with a space, after the version and time).
    private static func line(_ kind: String, _ fields: String) -> String {
        #"{"version": 1, "time": "2026-12-18T10:00:00.123456+00:00", "kind": "\#(kind)", \#(fields)}"#
    }

    private static func start(_ id: String, parent: String?, _ prompt: String, extra: String = "") -> String {
        let parent = parent.map { "\"\($0)\"" } ?? "null"
        return line("turn_started", #""prompt": "\#(prompt)", "run_id": "\#(id)", "parent_id": \#(parent)\#(extra)"#)
    }

    private static func message(_ id: String, _ text: String) -> String {
        line("Message", #""markdown": "\#(text)", "run_id": "\#(id)""#)
    }

    private static func tool(_ id: String, _ call: String, parentCall: String = "") -> String {
        line("ToolStarted", #""name": "shell", "call_id": "\#(call)", "run_id": "\#(id)", "parent_call_id": "\#(parentCall)""#)
    }

    private static func end(_ id: String, _ kind: String = "turn_completed") -> String {
        line(kind, #""run_id": "\#(id)""#)
    }

    private static func data(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }

    /// The digest leads with the same answer, state and questions as the whole journal would.
    private static func expectMatches(_ lines: [String], sourceLocation: SourceLocation = #_sourceLocation) -> PCodePeekDigest {
        let data = data(lines)
        let digest = PCodePeekDigest.parse(journalData: data)
        let full = PCodeConversationTree.parse(journalData: data)
        let quick = PCodeSessionResults.build(tree: digest.tree)
        let whole = PCodeSessionResults.build(tree: full)
        #expect(quick.latest == whole.latest, sourceLocation: sourceLocation)
        #expect(quick.pending == whole.pending, sourceLocation: sourceLocation)
        #expect(
            PCodeSessionResults.earlierQuestions(in: digest.tree) == PCodeSessionResults.earlierQuestions(in: full),
            sourceLocation: sourceLocation)
        return digest
    }

    private static let twoTurns = [
        start("a", parent: nil, "Which options are there?"), tool("a", "1"), message("a", "#1 or #2"), end("a"),
        start("b", parent: "a", "Good point, do #1"), message("b", "Looking"), tool("b", "2"),
        message("b", "Done"), end("b"),
    ]

    @Test func leadsWithTheLatestAnswerAndKeepsEveryQuestion() {
        let digest = Self.expectMatches(Self.twoTurns)
        #expect(PCodeSessionResults.build(tree: digest.tree).latest?.markdown == "Done")
        #expect(PCodeSessionResults.earlierQuestions(in: digest.tree).map(\.prompt) == ["Which options are there?"])
        #expect(digest.tree.nodesByID["a"]?.response == "", "earlier answers are left for later")
    }

    @Test func goesBackPastTurnsWithoutAnAnswer() {
        let digest = Self.expectMatches(Self.twoTurns + [
            Self.start("c", parent: "b", "more"), Self.message("c", "half"), Self.end("c", "turn_cancelled"),
            Self.start("d", parent: "c", "again"), Self.message("d", "note"), Self.tool("d", "3"), Self.end("d"),
        ])
        let results = PCodeSessionResults.build(tree: digest.tree)
        #expect(results.latest?.id == "b")
        #expect(results.pending == .noAnswer(.completed))
    }

    @Test func aBlankMessageAfterToolsIsNotAnAnswer() {
        let digest = Self.expectMatches(Self.twoTurns + [
            Self.start("c", parent: "b", "more"), Self.message("c", "Let me check"), Self.tool("c", "3"),
            Self.message("c", #"\n"#), Self.end("c"),
        ])
        #expect(PCodeSessionResults.build(tree: digest.tree).latest?.id == "b")
    }

    @Test func nestedCallsAndSideQuestionsDoNotHideTheAnswer() {
        _ = Self.expectMatches(Self.twoTurns + [
            Self.start("side", parent: "b", "btw", extra: #", "side": true"#),
            Self.message("side", "aside"), Self.tool("side", "4"), Self.end("side"),
        ])
        _ = Self.expectMatches([
            Self.start("a", parent: nil, "one"), Self.message("a", "answer"),
            Self.tool("a", "5", parentCall: "4"), Self.end("a"),
        ])
    }

    @Test func followsTheSelectedBranch() {
        let digest = Self.expectMatches(Self.twoTurns + [
            Self.start("c", parent: "a", "Do #2 instead"), Self.message("c", "Other"), Self.end("c"),
            Self.line("tree_selected", #""node_id": "b""#),
        ])
        #expect(PCodeSessionResults.build(tree: digest.tree).latest?.markdown == "Done")
    }

    @Test func aContinuationAnswersTheQuestionItContinues() {
        let lines = Self.twoTurns + [
            Self.start("w", parent: "b", "worker finished", extra: #", "continuation": true"#),
            Self.message("w", "All merged"), Self.end("w"),
        ]
        let digest = Self.expectMatches(lines)
        #expect(PCodeSessionResults.build(tree: digest.tree).latest?.markdown == "All merged")
        #expect(PCodeSessionResults.earlierQuestions(in: digest.tree).map(\.id) == ["a"])
        let full = PCodeConversationTree.parse(journalData: Self.data(lines))
        let asked = PCodeSessionResults.Question(id: "a", prompt: "")
        #expect(PCodeSessionResults.answer(to: asked, in: full)?.markdown == "#1 or #2")
        #expect(PCodeSessionResults.answer(to: .init(id: "b", prompt: ""), in: full)?.markdown == "All merged")
    }

    @Test func readsTheSelectedBranchsLatestPlan() {
        func plan(_ id: String, _ text: String) -> String {
            Self.line("PlanUpdated", #""items": [{"id": "1", "content": "\#(text)", "status": "pending"}], "run_id": "\#(id)""#)
        }
        let lines = [
            Self.start("a", parent: nil, "one"), plan("a", "old"), plan("a", "kept"), Self.message("a", "x"), Self.end("a"),
            Self.start("b", parent: "a", "two"), plan("b", "dropped"), Self.message("b", "y"), Self.end("b"),
            Self.line("tree_selected", #""node_id": "a""#),
        ]
        let digest = Self.expectMatches(lines)
        #expect(digest.plan == PCodeLiveTranscriptController.settledJournal(inJournal: Self.data(lines)).plan)
        #expect(digest.plan.map(\.content) == ["kept"])
    }

    @Test func emptyAndTornJournalsAreHarmless() {
        #expect(!PCodePeekDigest.parse(journalData: Data()).hasAnswer)
        let torn = Self.twoTurns.joined(separator: "\n") + "\n" + #"{"version": 1, "kind": "turn_sta"#
        #expect(PCodePeekDigest.parse(journalData: Data(torn.utf8)).hasAnswer)
    }

    @Test func onlyTheNewestQuestionsShowUntilAsked() {
        func questions(_ count: Int) -> [PCodeSessionResults.Question] {
            (0..<count).map { .init(id: "\($0)", prompt: "q\($0)") }
        }
        #expect(PCodeEarlierQuestionsView.visible(questions(4), showsAll: false).count == 4)
        #expect(PCodeEarlierQuestionsView.visible(questions(9), showsAll: false).map(\.id) == ["6", "7", "8"])
        #expect(PCodeEarlierQuestionsView.visible(questions(9), showsAll: true).count == 9)
    }

    @Test @MainActor func theCacheFollowsTheFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("s1/transcript.jsonl")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.data(Self.twoTurns).write(to: file)
        let cache = PCodePeekDigestCache(root: root)
        #expect(cache.cached("s1") == nil)
        let first = await cache.load("s1")
        #expect(first?.hasAnswer == true)
        #expect(cache.cached("s1") == first)
        #expect(await cache.loadFullTree("s1")?.nodesByID["a"]?.finalAnswer == "#1 or #2")

        try Self.data(Self.twoTurns + [
            Self.start("c", parent: "b", "next"), Self.message("c", "Newer"), Self.end("c"),
        ]).write(to: file)
        #expect(cache.cached("s1") == nil)
        #expect(await cache.load("s1").map { PCodeSessionResults.build(tree: $0.tree).latest?.markdown } == "Newer")
        #expect(await cache.load("missing") == nil)
    }
}
