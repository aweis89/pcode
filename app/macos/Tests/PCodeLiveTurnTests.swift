import CoreGraphics
import Foundation
import Testing
@testable import Pcode

/// The live message and turn on their own, with no view and a clock the test moves.
struct PCodeLiveTurnTests {
    private final class Clock {
        var now: TimeInterval = 100
    }

    private static func message(_ clock: Clock = Clock()) -> PCodeLiveMessage {
        PCodeLiveMessage(id: "m", clock: { clock.now })
    }

    private static func words(_ row: PCodeTranscriptItem?) -> String? {
        row?.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func settle(_ message: PCodeLiveMessage, _ delta: String) -> PCodeLiveMessage.Settled {
        message.settle(message.append(delta))
    }

    private static func row(_ id: String, _ markdown: String = "Text", spacing: CGFloat = 10) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id, payload: .prose(markdown: markdown, referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: spacing)
    }

    @discardableResult
    private static func begin(_ turn: PCodeLiveTurn, isSide: Bool = false, at start: TimeInterval? = nil)
        -> PCodeTranscriptItem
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
        #expect(settled.draftedRow?.id == "m-b0")
        #expect(Self.words(settled.draftedRow) == "Some words and more still.")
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
        #expect(settled.draftedRow?.spacingAfter == gap.spacing)

        let together = Self.settle(Self.message(), "Above.\n\n# Head\n\n")
        #expect(together.gapAbove == nil)
        #expect(together.newRows.first?.spacingAfter == gap.spacing)
    }

    @Test func rowsReadInTheDraftAreCounted() {
        let message = Self.message()
        _ = message.append("1. First\n2. Second\n")
        _ = message.updateDraft(minimumInterval: 0)
        let settled = Self.settle(message, "   ```sh\n   make\n   ```\n3. Third\n\n# Next\n\n")
        #expect(settled.draftedRow != nil)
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
        #expect(!PCodeLiveMessage(id: "other").draftDue(timer))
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

    @Test func anOpenFenceIsNotDrafted() {
        let message = Self.message()
        #expect(message.append("```\nlet a = 1\n").isEmpty)
        guard case .unchanged = message.updateDraft(minimumInterval: 0) else {
            Issue.record("a fence shows once it closes")
            return
        }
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
        let shown = PCodeTranscriptItem(
            id: "m-b0",
            payload: .prose(markdown: "a", referenceDefinitions: "", copyMarkdown: nil, showCopyButton: true),
            spacingAfter: 4, revision: 6, depth: 2, turnID: "t")
        let expected = PCodeTranscriptItem(
            id: "m-b0", payload: .prose(markdown: "a", referenceDefinitions: "", copyMarkdown: "whole"),
            spacingAfter: 4)
        #expect(PCodeMessageRows.difference(from: shown, to: expected) == .proseMetadataOnly)
        #expect(PCodeMessageRows.difference(from: shown, to: expected.withSpacingAfter(9)) == .contentChanged)
        let updated = PCodeMessageRows.reconciled(shown, to: expected, spacingAfter: 4)
        #expect(updated.payload == .prose(
            markdown: "a", referenceDefinitions: "", copyMarkdown: "whole", showCopyButton: true))
        #expect(updated.revision == 7 && updated.depth == 2 && updated.turnID == "t")
        #expect(PCodeMessageRows.difference(from: updated, to: expected) == .identical)
    }

    // MARK: Which turn is open

    @Test func aSideTurnsEndLeavesTheMainTurnStreamingAndTimed() {
        let turn = PCodeLiveTurn()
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
        let turn = PCodeLiveTurn()
        turn.outputArrived()
        #expect(turn.isStreaming)
        #expect(turn.currentMessage() === turn.currentMessage())
        #expect(turn.currentMessage().id == "stream-msg-1")
        turn.rowsReplaced()
        #expect(!turn.isStreaming && turn.message == nil)
        #expect(turn.currentMessage().id == "stream-msg-2")
    }

    @Test func numberingOnlyGoesUp() {
        let turn = PCodeLiveTurn()
        turn.continueNumbering(turns: 4, messages: 2)
        turn.continueNumbering(turns: 1, messages: 7)
        #expect(Self.begin(turn).id == "stream-turn-5-prompt")
        #expect(turn.currentMessage().id == "stream-msg-8")
    }

    // MARK: Endings

    private static func ending(
        _ turn: PCodeLiveTurn, _ status: PCodePeekTurn.Status = .complete, suppressed: Bool = false,
        lastRow: PCodeTranscriptItem?
    ) -> PCodeLiveTurn.Ending {
        turn.ending(status: status, suppressStatusBadge: suppressed, lastRow: lastRow, rowCount: 3)
    }

    @Test func theAnswersLastRowDecidesWhereItsCopyButtonGoes() {
        let turn = PCodeLiveTurn()
        let answer = PCodeLiveTurn.Answer(messageID: "m", lastRowID: "m-b0", markdown: "whole")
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
        let code = PCodeTranscriptItem(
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
        let turn = PCodeLiveTurn()
        turn.messageFinished(.init(messageID: "m", lastRowID: "m-b0", markdown: "whole"))
        Self.begin(turn)
        guard case .gap = Self.ending(turn, lastRow: Self.row("m-b0")) else {
            Issue.record("the answer belonged to the turn before")
            return
        }
    }

    @Test func notesStraightAfterAFailureCarryItsClosingGap() throws {
        let turn = PCodeLiveTurn()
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
        #expect(first.tailSpacing == 6 && first.note.spacingAfter == PCodeLiveTurn.endSpacing)
        let second = try #require(turn.joinFailedTurn(Self.row("n2"), below: "n1"))
        #expect(second.tailSpacing == 4)
        _ = turn.beginContinuation(kind: .retry, turnID: nil, startedAt: nil)
        #expect(turn.joinFailedTurn(Self.row("n3"), below: "n2") == nil)
    }
}
