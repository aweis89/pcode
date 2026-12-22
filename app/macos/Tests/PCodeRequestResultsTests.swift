import Foundation
import Testing
@testable import Pcode

/// What a result makes of everything said about one request, read the way a journal has it,
/// by the whole-journal parser and by Peek's quick digest alike.
struct PCodeRequestResultsTests {
    private static let writeUp = "Merged to master.\n\n" + String(repeating: "What changed and why. ", count: 60)

    private static func start(_ id: String, _ parent: String?, _ prompt: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        ["kind": "turn_started", "run_id": id, "parent_id": parent ?? NSNull(), "prompt": prompt]
            .merging(extra) { $1 }
    }
    private static func say(_ id: String, _ text: String, calls: Int = 0) -> [[String: Any]] {
        [["kind": "Message", "run_id": id, "markdown": text],
         ["kind": "ResponseEnd", "run_id": id, "tool_calls": calls]]
    }
    private static func tool(_ id: String) -> [String: Any] {
        ["kind": "ToolStarted", "run_id": id, "call_id": UUID().uuidString, "name": "shell"]
    }
    private static func steer(_ id: String, _ text: String) -> [String: Any] {
        ["kind": "steering", "run_id": id, "prompt": text]
    }
    private static func end(_ id: String, _ kind: String = "turn_completed") -> [String: Any] {
        ["kind": kind, "run_id": id]
    }

    private static func results(_ records: [[String: Any]]) throws -> PCodeSessionResults {
        // As Python writes it: `kind` early in the line, a space after the colon.
        let lines = try records.map { record in
            let rest = String(decoding: try JSONSerialization.data(
                withJSONObject: record.filter { $0.key != "kind" }), as: UTF8.self)
            return #"{"version": 1, "time": "2026-12-18T10:00:00.123456+00:00", "kind": "\#(record["kind"]!)", "#
                + rest.dropFirst()
        }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        let whole = PCodeSessionResults.build(tree: PCodeConversationTree.parse(journalData: data))
        let digest = PCodeSessionResults.build(tree: PCodePeekDigest.parse(journalData: data).tree)
        #expect(digest.latest == whole.latest)
        #expect(digest.unanswered == whole.unanswered)
        #expect(digest.pending == whole.pending)
        return whole
    }

    @Test func aLateReportKeepsTheWriteUpInFull() throws {
        let results = try Self.results(
            [Self.start("a", nil, "Fix it"), Self.tool("a")]
                + Self.say("a", "Waiting for the review.")
                + [Self.tool("a")] + Self.say("a", Self.writeUp)
                + Self.say("a", "That's the late report from w1. Nothing else to change.") + [Self.end("a")])
        let latest = try #require(results.latest)
        #expect(latest.markdown.hasPrefix("That's the late report"))
        #expect(latest.fuller?.markdown == Self.writeUp)
        #expect(latest.earlierReplies.map(\.markdown) == ["Waiting for the review."])
        #expect(latest.fullText.hasPrefix("Merged to master."))
    }

    @Test func anInterimReplyNeverOutranksTheWriteUpAfterIt() throws {
        let results = try Self.results(
            [Self.start("a", nil, "Fix it")] + Self.say("a", String(repeating: "Committed. ", count: 80))
                + Self.say("a", Self.writeUp) + [Self.end("a")])
        #expect(results.latest?.markdown == Self.writeUp)
        #expect(results.latest?.fuller == nil)
        #expect(results.latest?.earlierReplies.count == 1)
    }

    @Test func aFinishedJobIsNotTheUsersQuestion() throws {
        let records = [Self.start("a", nil, "Ship it")] + Self.say("a", Self.writeUp) + [Self.end("a")]
            + [Self.start("j", "a", "[j65] tests → exit 0", ["source": "job"])]
            + Self.say("j", "All green.") + [Self.end("j")]
        let latest = try #require(try Self.results(records).latest)
        #expect(latest.id == "j")
        #expect(latest.title == "Ship it")
        #expect(latest.transcriptTurnID == "a")
        #expect(latest.isContinuation)
        #expect(latest.fuller?.markdown == Self.writeUp)
        // Nor one of the earlier questions once the user asks something else.
        let more = try Self.results(records + [Self.start("b", "j", "Thanks, next")] + Self.say("b", "Done") + [Self.end("b")])
        #expect(more.latest?.title == "Thanks, next")
        #expect(more.latest?.fuller == nil)
    }

    @Test func repliesToMidTurnMessagesAreKeptWithTheirQuestion() throws {
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Fix it"), Self.tool("a"), Self.steer("a", "Does it"), Self.steer("a", "scale?")]
                + Self.say("a", "Yes, it's linear.", calls: 1) + [Self.tool("a")]
                + Self.say("a", "Looking further.", calls: 1) + [Self.tool("a")]
                + Self.say("a", "Fixed.") + [Self.end("a")]).latest)
        #expect(latest.markdown == "Fixed.")
        #expect(latest.earlierReplies.map(\.question) == ["Does it\n\nscale?"])
        #expect(latest.earlierReplies.map(\.markdown) == ["Yes, it's linear."])
    }

    @Test func aWriteUpAfterMoreWorkIsNotTheReplyToAMidTurnMessage() throws {
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Fix it"), Self.tool("a"), Self.steer("a", "Check the docs too"), Self.tool("a")]
                + Self.say("a", Self.writeUp) + Self.say("a", "All green.") + [Self.end("a")]).latest)
        #expect(latest.fuller?.markdown == Self.writeUp)
        #expect(latest.earlierReplies.isEmpty)
    }

    @Test func anotherSessionsMessageIsNotTheUsers() throws {
        var message = Self.steer("a", "Status?")
        message["source"] = "conductor"
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Fix it"), message] + Self.say("a", "Halfway.", calls: 1) + [Self.tool("a")]
                + Self.say("a", "Fixed.") + [Self.end("a")]).latest)
        #expect(latest.earlierReplies.map(PCodeResultReplies.label) == ["Conductor: Status?"])
    }

    @Test func everyMessageOfAStopIsKept() throws {
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Look"), ["kind": "Message", "run_id": "a", "markdown": "One"]]
                + Self.say("a", "Two") + Self.say("a", "Three") + [Self.end("a")]).latest)
        #expect(latest.earlierReplies.map(\.markdown) == ["One", "Two"])
    }

    @Test func aReportAfterAFailedRequestDoesNotAnswerIt() throws {
        let failed = [Self.start("a", nil, "First")] + Self.say("a", "One") + [Self.end("a")]
            + [Self.start("b", "a", "Second"), Self.end("b", "turn_failed")]
            + [Self.start("j", "b", "[j1] tests → exit 0", ["source": "job"])] + Self.say("j", "Green.") + [Self.end("j")]
        let results = try Self.results(failed)
        #expect(results.pending == .noAnswer(.failed))
        #expect(results.unanswered.map(\.prompt) == ["Second"])
        #expect(results.latest?.title == "[j1] tests → exit 0")
        // Trying the request again does.
        let retried = try Self.results(failed
            + [Self.start("r", "j", "", ["continuation": true, "continue_kind": "retry"])]
            + Self.say("r", "Two") + [Self.end("r")])
        #expect(retried.pending == nil)
        #expect(retried.unanswered.isEmpty)
        #expect(retried.latest?.title == "Second")
    }

    @Test func regeneratingAReportKeepsTheWriteUp() throws {
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Ship it")] + Self.say("a", Self.writeUp) + [Self.end("a")]
                + [Self.start("j", "a", "[j1] tests → exit 0", ["source": "job"])] + Self.say("j", "Green.") + [Self.end("j")]
                + [Self.start("r", "j", "", ["continuation": true, "continue_kind": "regenerate"])]
                + Self.say("r", "All passed.") + [Self.end("r")]).latest)
        #expect(latest.markdown == "All passed.")
        #expect(latest.fuller?.markdown == Self.writeUp)
        #expect(latest.earlierReplies.isEmpty)
    }

    @Test func aToolInsideTheResponseMakesItsTextANote() throws {
        // Provider-run tools sit between the text and the end of its response.
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Look"), ["kind": "Message", "run_id": "a", "markdown": "Searching"], Self.tool("a"),
             ["kind": "ResponseEnd", "run_id": "a", "tool_calls": 0]]
                + Self.say("a", "Found it.") + [Self.end("a")]).latest)
        #expect(latest.earlierReplies.isEmpty)
    }

    @Test func aFailedRequestIsNamed() throws {
        let results = try Self.results(
            [Self.start("a", nil, "First")] + Self.say("a", "One") + [Self.end("a")]
                + [Self.start("b", "a", "Second"), Self.end("b", "turn_cancelled")]
                + [Self.start("c", "b", "Third"), Self.end("c", "turn_failed")])
        #expect(results.pending == .noAnswer(.failed))
        #expect(results.latest?.markdown == "One")
        #expect(results.unanswered.map(\.prompt) == ["Second", "Third"])
    }

    @Test func aRegeneratedAnswerReplacesTheOneBefore() throws {
        let latest = try #require(try Self.results(
            [Self.start("a", nil, "Explain")] + Self.say("a", Self.writeUp) + [Self.end("a")]
                + [Self.start("r", "a", "", ["continuation": true, "continue_kind": "regenerate"])]
                + Self.say("r", "Short.") + [Self.end("r")]).latest)
        #expect(latest.markdown == "Short.")
        #expect(latest.fuller == nil)
        #expect(latest.earlierReplies.isEmpty)
    }

    // MARK: Status line

    private static func pullRequest(
        _ state: PCodeBranchPR.State, checkedAt: Date
    ) -> PCodeSessionResults.PullRequest {
        .init(number: 12, title: "Fix", url: nil, status: nil, state: state, checksLabel: "Checks passed",
              reviewLabel: "", checkedAt: checkedAt)
    }

    @Test func theStatusLineSaysHowOldAnOpenPullRequestIs() throws {
        let now = Date()
        var results = try Self.results([Self.start("a", nil, "First")] + Self.say("a", "One") + [Self.end("a")])
        func pr(_ state: PCodeBranchPR.State, hours: Double) -> String? {
            results.work = .init(pullRequest: Self.pullRequest(state, checkedAt: now.addingTimeInterval(-hours * 3600)))
            return results.statusFacts(now: now).first { $0.id == "pr" }?.text
        }
        #expect(pr(.open, hours: 0.1) == "PR #12 open · Checks passed")
        #expect(pr(.open, hours: 5) == "PR #12 open · Checks passed · 5h ago")
        #expect(pr(.open, hours: 72) == "PR #12 open · Checks passed · 3d ago")
        #expect(pr(.merged, hours: 72) == "PR #12 merged")
        #expect(results.statusFacts(now: now).first?.text == "Finished")
    }

    @Test func theStatusLineShowsAFailureAndWhatTheSessionWaitsFor() throws {
        let results = try Self.results([Self.start("a", nil, "First"), Self.end("a", "turn_failed")])
        let question = PCodeSessionAttention(id: "1", sessionID: "s", kind: "question", message: "", question: "Ship?")
        let finished = PCodeSessionAttention(id: "2", sessionID: "s", kind: "completed", message: "Done")
        #expect(results.statusFacts(attention: question).map(\.id) == ["turn", "attention"])
        #expect(results.statusFacts(attention: question).map(\.help) == ["", "Ship?"])
        #expect(results.statusFacts(attention: finished).map(\.text) == ["Failed"])
    }
}
