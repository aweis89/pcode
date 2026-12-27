import CoreGraphics
import Foundation
import Testing
@testable import Pcode

/// The live message and turn on their own, with no view and a clock the test moves.
struct LiveTurnTests {
    private final class Clock {
        var now: TimeInterval = 100
    }

    private static func message(_ clock: Clock = Clock()) -> LiveMessage {
        LiveMessage(id: "m", clock: { clock.now })
    }

    private static func words(_ row: TranscriptItem?) -> String? {
        row?.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func settle(_ message: LiveMessage, _ delta: String) -> LiveMessage.Settled {
        message.settle(message.append(delta))
    }

    private static func row(_ id: String, _ markdown: String = "Text", spacing: CGFloat = 10) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prose(markdown: markdown, referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: spacing)
    }

    @discardableResult
    private static func begin(_ turn: LiveTurn, isSide: Bool = false, at start: TimeInterval? = nil)
        -> TranscriptItem
    {
        turn.begin(
            prompt: "Hi", isSide: isSide, turnID: "t", isMainTurn: true, label: "", promptSource: "", startedAt: start)
    }

    // MARK: A message's rows

    @Test func aDraftGrowsInOneRowThatItsBlockThenTakes() throws {
        let message = Self.message()
        #expect(message.append("Some words ").isEmpty)
        guard case .newRow(let first) = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected a new row")
            return
        }
        #expect(first.id == "m-b0" && Self.words(first) == "Some words")
        guard case .unchanged = message.updateDraft(minimumInterval: 0) else {
            Issue.record("nothing new to show")
            return
        }
        _ = message.append("and more ")
        guard case .grown(let grown) = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected the same row to grow")
            return
        }
        #expect(grown.id == "m-b0" && Self.words(grown) == "Some words and more")

        let settled = Self.settle(message, "still.\n\nNext.\n\n")
        #expect(settled.draftedRows.map(\.id) == ["m-b0"])
        #expect(Self.words(settled.draftedRows.first) == "Some words and more still.")
        #expect(settled.newRows.map(\.id) == ["m-b1"])
        #expect(settled.shownCount == 0)
        #expect(settled.gapAbove == nil)
    }

    @Test func aHeadingSpacesWhicheverRowIsAboveIt() throws {
        let settledAbove = Self.message()
        _ = Self.settle(settledAbove, "Above.\n\n")
        let gap = try #require(Self.settle(settledAbove, "# Head\n\n").gapAbove)
        #expect(gap.rowID == "m-b0")

        let drafted = Self.message()
        _ = drafted.append("Above ")
        _ = drafted.updateDraft(minimumInterval: 0)
        let settled = Self.settle(drafted, "it.\n\n# Head\n\n")
        #expect(settled.gapAbove == nil)
        #expect(settled.draftedRows.first?.spacingAfter == gap.spacing)

        let together = Self.settle(Self.message(), "Above.\n\n# Head\n\n")
        #expect(together.gapAbove == nil)
        #expect(together.newRows.first?.spacingAfter == gap.spacing)
    }

    @Test func rowsReadInTheDraftAreCounted() {
        let message = Self.message()
        _ = message.append("1. First\n2. Second\n")
        _ = message.updateDraft(minimumInterval: 0)
        let settled = Self.settle(message, "   ```sh\n   make\n   ```\n3. Third\n\n# Next\n\n")
        #expect(settled.draftedRows.count == 1)
        #expect(settled.newRows.prefix(settled.shownCount).allSatisfy { $0.kind == .prose })
        #expect(settled.shownCount == 1)
    }

    @Test func aGrowingDraftWaitsItsIntervalAndANewOneDoesNot() throws {
        let clock = Clock()
        let message = Self.message(clock)
        _ = message.append("One ")
        guard case .newRow = message.updateDraft(minimumInterval: 5) else {
            Issue.record("a new row never waits")
            return
        }
        _ = message.append("two ")
        clock.now += 2
        guard case .waiting(let timer) = message.updateDraft(minimumInterval: 5) else {
            Issue.record("expected to wait")
            return
        }
        #expect(abs(timer.delay - 3) < 0.001)
        // One timer at a time.
        guard case .unchanged = message.updateDraft(minimumInterval: 5) else {
            Issue.record("already waiting")
            return
        }
        clock.now += 3
        #expect(message.draftDue(timer))
        guard case .grown(let row) = message.updateDraft(minimumInterval: 5) else {
            Issue.record("expected the words held back")
            return
        }
        #expect(Self.words(row) == "One two")
    }

    @Test func aTimerIsStaleOnceItsBlockOrMessageIsOver() {
        let message = Self.message()
        _ = message.append("One ")
        _ = message.updateDraft(minimumInterval: 5)
        _ = message.append("two ")
        guard case .waiting(let timer) = message.updateDraft(minimumInterval: 5) else {
            Issue.record("expected to wait")
            return
        }
        #expect(!LiveMessage(id: "other").draftDue(timer))
        _ = Self.settle(message, "three.\n\n")
        #expect(!message.draftDue(timer))
        // The next block isn't held up by the wait it outlived.
        _ = message.append("Next ")
        guard case .newRow(let next) = message.updateDraft(minimumInterval: 5) else {
            Issue.record("expected a new row")
            return
        }
        #expect(next.id == "m-b1")
    }

    private static func code(_ rows: [TranscriptItem]) -> [String] {
        rows.compactMap {
            if case .codeBlock(_, let code, _, _, _, _) = $0.payload { return code }
            return nil
        }
    }

    @Test func anOpenFenceShowsItsCompleteLines() throws {
        let message = Self.message()
        _ = message.append("```swift\n")
        guard case .unchanged = message.updateDraft(minimumInterval: 0) else {
            Issue.record("no code yet")
            return
        }
        _ = message.append("let a = 1\nlet b")
        guard case .code(let none, let first) = message.updateDraft(minimumInterval: 0, includesProse: false) else {
            Issue.record("expected a code row")
            return
        }
        #expect(none.isEmpty && first.map(\.id) == ["m-b0"] && Self.code(first) == ["let a = 1"])
        _ = message.append(" = [2]: \n")
        guard case .code(let grown, let new) = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected the row to grow")
            return
        }
        #expect(new.isEmpty && Self.code(grown) == ["let a = 1\nlet b = [2]: "])
        let settled = Self.settle(message, "```\n\nAfter.\n\n")
        #expect(Self.code(settled.draftedRows) == ["let a = 1\nlet b = [2]: "])
        #expect(settled.newRows.map(\.id) == ["m-b1"])
        _ = message.settle(message.finish())
        #expect(try #require(message.finalRows()).extraRowIDs.isEmpty)
    }

    /// A long fence goes on in a second row, and settles as the rows it was shown in.
    @Test func aLongFenceDraftsTheChunksItSettlesAs() throws {
        let message = Self.message()
        let line = "print(1)\n", limit = TranscriptMarkdown.maxCodeLinesPerItem
        _ = message.append("```\n" + String(repeating: line, count: limit))
        _ = message.updateDraft(minimumInterval: 0)
        _ = message.append(line)
        guard case .code(let changed, let new) = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected another row")
            return
        }
        #expect(changed.map(\.id) == ["m-b0"] && changed.first?.spacingAfter == 0)
        #expect(new.map(\.id) == ["m-b1"])
        #expect(message.draftRowID == "m-b1")
        _ = message.append(line)
        guard case .code(let last, _) = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected the last row to grow")
            return
        }
        #expect(last.map(\.id) == ["m-b1"])
        let settled = Self.settle(message, "```\n\n")
        #expect(settled.draftedRows.map(\.id) == ["m-b0", "m-b1"] && settled.newRows.isEmpty)
        #expect(settled.draftedRows.map(\.codeBlockGroupID) == [changed[0].codeBlockGroupID, new[0].codeBlockGroupID])
        _ = message.finish()
        let finished = try #require(message.finalRows())
        #expect(finished.rows.count == 2 && finished.extraRowIDs.isEmpty)
        #expect(finished.rows[1].codeBlockGroupID == new[0].codeBlockGroupID)
    }

    /// Tokens that don't finish a line change nothing, and cost nothing.
    @Test func anUnfinishedLineOfCodeIsNoUpdate() {
        let message = Self.message()
        _ = message.append("```\nlet a = 1\n")
        _ = message.updateDraft(minimumInterval: 0)
        #expect(message.isDraftingCode)
        _ = message.append("let b")
        guard case .unchanged = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected to wait for the whole line")
            return
        }
    }

    @Test(arguments: ["```chart\nbar | Speed\n", "~~~\n", "```a`b```\ntext\n", "| a |\n|---|\n| 1 |\n"])
    func whatIsNoCodeYetIsNotDraftedAsCode(source: String) {
        let message = Self.message()
        _ = message.append(source)
        if case .code = message.updateDraft(minimumInterval: 0) { Issue.record("drafted as code") }
    }

    // MARK: A finished message

    @Test func finishingGivesTheWholeDocumentsRows() throws {
        let message = Self.message()
        _ = Self.settle(message, "See [the guide][docs].\n\n")
        _ = Self.settle(message, "[docs]: https://example.com\n\nTail")
        let rest = message.settle(message.finish())
        #expect(rest.newRows.map(\.id) == ["m-b1"])
        let finished = try #require(message.finalRows())
        #expect(finished.rows.map(\.id) == ["m-b0", "m-b1"])
        #expect(finished.extraRowIDs.isEmpty)
        #expect(finished.answer?.lastRowID == "m-b1")
        guard case .prose(_, let definitions, let copy, _, _, _) = finished.rows[0].payload else {
            Issue.record("expected prose")
            return
        }
        #expect(definitions.contains("https://example.com"))
        #expect(copy == finished.answer?.markdown)
    }

    @Test func aDraftNoBlockClaimsIsOneRowTooMany() throws {
        let message = Self.message()
        _ = Self.settle(message, "Words.\n\n")
        _ = message.append("\u{a0}  ")
        guard case .newRow = message.updateDraft(minimumInterval: 0) else {
            Issue.record("expected a draft")
            return
        }
        #expect(message.finish().isEmpty)
        #expect(try #require(message.finalRows()).extraRowIDs == ["m-b1"])
    }

    @Test func aMessageWithoutTextHasNoRows() {
        let message = Self.message()
        #expect(message.finish().isEmpty)
        #expect(message.finalRows() == nil)
    }

    @Test func reconcilingKeepsTheCopyButtonAndThePlaceOfTheRow() {
        let shown = TranscriptItem(
            id: "m-b0",
            payload: .prose(markdown: "a", referenceDefinitions: "", copyMarkdown: nil, showCopyButton: true),
            spacingAfter: 4, revision: 6, depth: 2, turnID: "t")
        let expected = TranscriptItem(
            id: "m-b0", payload: .prose(markdown: "a", referenceDefinitions: "", copyMarkdown: "whole"),
            spacingAfter: 4)
        #expect(MessageRows.difference(from: shown, to: expected) == .proseMetadataOnly)
        #expect(MessageRows.difference(from: shown, to: expected.withSpacingAfter(9)) == .contentChanged)
        let updated = MessageRows.reconciled(shown, to: expected, spacingAfter: 4)
        #expect(updated.payload == .prose(
            markdown: "a", referenceDefinitions: "", copyMarkdown: "whole", showCopyButton: true))
        #expect(updated.revision == 7 && updated.depth == 2 && updated.turnID == "t")
        #expect(MessageRows.difference(from: updated, to: expected) == .identical)
    }

    // MARK: Which turn is open

    @Test func aSideTurnsEndLeavesTheMainTurnStreamingAndTimed() {
        let turn = LiveTurn()
        Self.begin(turn, at: 50)
        Self.begin(turn, isSide: true, at: 70)
        let side = turn.close()
        #expect(side.wasSide && side.startedAt == nil)
        #expect(turn.isStreaming)
        let main = turn.close()
        #expect(!main.wasSide && main.startedAt == 50)
        #expect(!turn.isStreaming)
        #expect(turn.close().startedAt == nil)
    }

    @Test func outputCountsAsAStreamingTurnUntilRowsAreReplaced() {
        let turn = LiveTurn()
        turn.outputArrived()
        #expect(turn.isStreaming)
        #expect(turn.currentMessage() === turn.currentMessage())
        #expect(turn.currentMessage().id == "stream-msg-1")
        turn.rowsReplaced()
        #expect(!turn.isStreaming && turn.message == nil)
        #expect(turn.currentMessage().id == "stream-msg-2")
    }

    @Test func numberingOnlyGoesUp() {
        let turn = LiveTurn()
        turn.continueNumbering(turns: 4, messages: 2)
        turn.continueNumbering(turns: 1, messages: 7)
        #expect(Self.begin(turn).id == "stream-turn-5-prompt")
        #expect(turn.currentMessage().id == "stream-msg-8")
    }

    // MARK: Endings

    private static func ending(
        _ turn: LiveTurn, _ status: PeekTurn.Status = .complete, suppressed: Bool = false,
        lastRow: TranscriptItem?
    ) -> LiveTurn.Ending {
        turn.ending(status: status, suppressStatusBadge: suppressed, lastRow: lastRow, rowCount: 3)
    }

    @Test func theAnswersLastRowDecidesWhereItsCopyButtonGoes() {
        let turn = LiveTurn()
        let answer = LiveTurn.Answer(messageID: "m", lastRowID: "m-b0", markdown: "whole")
        Self.begin(turn)
        turn.messageFinished(answer)
        guard case .copyButton(.prose(_, _, "whole", true, _, _)) = Self.ending(turn, lastRow: Self.row("m-b0")) else {
            Issue.record("prose carries its own button")
            return
        }
        // Taken once: a turn ending again has no answer.
        guard case .gap = Self.ending(turn, lastRow: Self.row("m-b0")) else {
            Issue.record("expected only the closing gap")
            return
        }
        turn.messageFinished(answer)
        let code = TranscriptItem(
            id: "m-b0", payload: .codeBlock(language: "sh", code: "make", fullCopyCode: "make", showHeader: true, groupID: nil))
        guard case .copyRow(let row) = Self.ending(turn, lastRow: code) else {
            Issue.record("code gets a row below")
            return
        }
        #expect(row.id == "m-actions")
        turn.messageFinished(answer)
        guard case .gap = Self.ending(turn, lastRow: Self.row("a-note")) else {
            Issue.record("something else came after the answer")
            return
        }
        guard case .nothing = Self.ending(turn, lastRow: nil) else {
            Issue.record("no row to end on")
            return
        }
    }

    @Test func aNewTurnForgetsTheLastOnesAnswer() {
        let turn = LiveTurn()
        turn.messageFinished(.init(messageID: "m", lastRowID: "m-b0", markdown: "whole"))
        Self.begin(turn)
        guard case .gap = Self.ending(turn, lastRow: Self.row("m-b0")) else {
            Issue.record("the answer belonged to the turn before")
            return
        }
    }

    @Test func notesStraightAfterAFailureCarryItsClosingGap() throws {
        let turn = LiveTurn()
        Self.begin(turn)
        guard case .badge(let badge) = Self.ending(turn, .failed, lastRow: Self.row("a")) else {
            Issue.record("expected a badge")
            return
        }
        #expect(badge.id == "stream-turn-1-status-3")
        #expect(turn.joinFailedTurn(Self.row("n"), below: badge.id) == nil)

        guard case .gapBelowError = Self.ending(turn, .failed, suppressed: true, lastRow: Self.row("error", spacing: 6))
        else {
            Issue.record("the error note says it already")
            return
        }
        #expect(turn.joinFailedTurn(Self.row("n"), below: "elsewhere") == nil)
        let first = try #require(turn.joinFailedTurn(Self.row("n1", spacing: 4), below: "error"))
        #expect(first.tailSpacing == 6 && first.note.spacingAfter == LiveTurn.endSpacing)
        let second = try #require(turn.joinFailedTurn(Self.row("n2"), below: "n1"))
        #expect(second.tailSpacing == 4)
        _ = turn.beginContinuation(kind: .retry, turnID: nil, startedAt: nil)
        #expect(turn.joinFailedTurn(Self.row("n3"), below: "n2") == nil)
    }
}
