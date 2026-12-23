import AppKit
import Foundation
import Testing
@testable import Pcode

/// A live answer from its first words to the end of its turn: the rows it becomes, how they
/// type out, and that reading the turn back later gives the same rows.
@Suite(.serialized)
struct PCodeLiveAnswerTests {
    @MainActor private final class Fixture {
        let window: NSWindow
        let scrollView: PCodeTranscriptScrollView
        var doc: PCodeTranscriptDocumentView { scrollView.transcriptDocumentView }

        init(height: CGFloat = 600, pace: PCodeStreamingPaceMode = .typed) {
            let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
            scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
            scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: height)
            window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scrollView
            scrollView.layoutSubtreeIfNeeded()
            doc.groupTools = true
            doc.demoteNotes = false
            doc.foldsFinishedWork = true
            doc.foldsSections = true
            doc.reveals.paceMode = pace
            doc.liveTurn.minimumDraftInterval = 0
        }

        func step(_ frames: Int = 1) {
            for _ in 0..<frames { doc.stepDisplayLinkForTesting(dt: 1.0 / 120) }
        }

        /// The rows on screen whose text is still being uncovered.
        var sweepingRows: [PCodeTextKit2BlockView] {
            doc.subviews.compactMap { ($0 as? any PCodeTranscriptRowHosting)?.primaryTextView }
                .filter { $0.inkSweepFrontier != nil }
        }

        /// Displayed and raw rows describe the same transcript, in step with the layout.
        func expectConsistentRows(sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(doc.layoutEngine.entries.map(\.id) == doc.items.map(\.id), sourceLocation: sourceLocation)
            #expect(Set(doc.rawItems.map(\.id)).count == doc.rawItems.count, sourceLocation: sourceLocation)
            for (index, item) in doc.items.enumerated() {
                #expect(doc.indexOfItem(id: item.id) == index, sourceLocation: sourceLocation)
                #expect(
                    doc.layoutEngine.entries[index].spacingAfter == item.spacingAfter, sourceLocation: sourceLocation)
                if let raw = doc.rawItems.first(where: { $0.id == item.id }) {
                    #expect(raw.payload == item.payload, sourceLocation: sourceLocation)
                    #expect(raw.spacingAfter == item.spacingAfter, sourceLocation: sourceLocation)
                }
            }
        }
    }

    private static func words(_ item: PCodeTranscriptItem) -> String {
        item.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Rows of a message

    /// Any way of cutting an answer up ends in the rows of the whole answer.
    @Test(arguments: [1, 7, 40, 10_000]) @MainActor
    func anAnswerEndsInTheSameRowsHoweverItArrives(chunk: Int) {
        let markdown = """
            Opening paragraph with `code` and **bold** words.

            # A heading

            1. First
            2. Second
               ```sh
               make
               ```
            3. Third

            ```swift
            let a = 1

            let b = 2
            ```

            | Name | Value |
            | --- | --- |
            | one | two |

            See [the guide][docs].

            [docs]: https://example.com/guide

            Last words
            """
        let live = Fixture(), whole = Fixture()
        for fixture in [live, whole] { fixture.doc.beginStreamingTurn(prompt: "Explain") }
        live.doc.beginStreamingMessage(id: "m")
        var rest = Substring(markdown)
        while !rest.isEmpty {
            live.doc.appendStreamingDelta(String(rest.prefix(chunk)))
            rest = rest.dropFirst(chunk)
        }
        live.doc.finishStreamingMessage()
        whole.doc.appendCompleteMessage(id: "m", markdown: markdown)
        live.expectConsistentRows()
        #expect(live.doc.items.map(\.id) == whole.doc.items.map(\.id))
        #expect(live.doc.items.map(\.payload) == whole.doc.items.map(\.payload))
        #expect(live.doc.items.map(\.spacingAfter) == whole.doc.items.map(\.spacingAfter))
    }

    @Test @MainActor func anOpenFenceShowsNothingUntilItCloses() {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        doc.appendStreamingDelta("```swift\nlet a = 1\n")
        doc.appendStreamingDelta("\nlet b = 2\n")
        #expect(doc.items.map(\.kind) == [.prompt])
        doc.appendStreamingDelta("```\n\nThen ")
        #expect(doc.items.map(\.kind) == [.prompt, .codeBlock, .prose])
        #expect(doc.items.dropFirst().map(\.id) == ["m-b0", "m-b1"])
        fixture.expectConsistentRows()
    }

    @Test @MainActor func aFenceStillOpenAtTheEndBecomesARow() {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        doc.appendStreamingDelta("Look:\n\n```swift\nlet a = 1\n")
        #expect(doc.items.map(\.kind) == [.prompt, .prose])
        doc.finishStreamingTurn(status: .cancelled)
        #expect(doc.items.map(\.kind) == [.prompt, .prose, .codeBlock, .status])
        fixture.expectConsistentRows()
    }

    /// A heading pushes the row above it away, whether that row is settled, drafted or
    /// settles in the same piece.
    @Test(arguments: [
        ["Above.\n\n", "# Head\n\n"], ["Above ", "it.\n\n# Head\n\n"], ["Above it.\n\n# Head\n\n"],
    ]) @MainActor
    func aHeadingSpacesTheRowAbove(deltas: [String]) {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        for delta in deltas { doc.appendStreamingDelta(delta) }
        fixture.expectConsistentRows()
        let whole = Fixture()
        whole.doc.beginStreamingTurn(prompt: "Explain")
        whole.doc.appendCompleteMessage(id: "m", markdown: deltas.joined())
        #expect(doc.items.map(\.spacingAfter) == whole.doc.items.map(\.spacingAfter))
    }

    /// The words waiting for the interval show by themselves, and a wait outlived by its
    /// block shows nothing twice.
    @Test @MainActor func wordsHeldBackByTheIntervalShowOnTheirOwn() async throws {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.liveTurn.minimumDraftInterval = 0.1
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        doc.appendStreamingDelta("One ")
        doc.appendStreamingDelta("two ")
        doc.appendStreamingDelta("three ")
        #expect(doc.items.dropFirst().map(Self.words) == ["One"])
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(doc.items.dropFirst().map(Self.words) == ["One two three"])

        doc.appendStreamingDelta("four ")
        doc.appendStreamingDelta("five ")
        doc.appendStreamingDelta("end.\n\nNext ")
        #expect(doc.items.dropFirst().map(Self.words) == ["One two three four five end.", "Next"])
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(doc.items.dropFirst().map(Self.words) == ["One two three four five end.", "Next"])
        fixture.expectConsistentRows()
    }

    /// Words read in the draft don't type out again when the block settles as several rows.
    @Test @MainActor func rowsTheDraftShowedStayShownWhenItSplits() throws {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        doc.appendStreamingDelta("- Item\n  - one\n  - two\n  - three\n")
        fixture.step(2000)
        doc.appendStreamingDelta("    ```sh\n    make\n    ```\n\n# Next\n\n")
        let code = try #require(doc.items.firstIndex { $0.kind == .codeBlock })
        #expect(doc.items[..<code].dropFirst(2).allSatisfy { doc.reveals.progress(of: $0.id) == nil })
        #expect(doc.reveals.progress(of: doc.items[code].id) != nil)
    }

    /// A no-break space drafts as text but is no block of the finished answer: its row goes,
    /// from between the answer and what arrived below it.
    @Test @MainActor func aDraftedRowNoBlockClaimsGoesWhenTheMessageFinishes() {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        doc.appendStreamingDelta("The answer.\n\n\u{a0}  ")
        doc.upsertItem(PCodeTranscriptItem(id: "note", payload: .note(text: "Below", tone: .info), spacingAfter: 6))
        #expect(doc.items.dropFirst().map(\.id) == ["m-b0", "m-b1", "note"])
        doc.finishStreamingMessage()
        #expect(doc.items.dropFirst().map(\.id) == ["m-b0", "note"])
        #expect(doc.rawItems.dropFirst().map(\.id) == ["m-b0", "note"])
        #expect(doc.reveals.progress(of: "m-b1") == nil)
        fixture.expectConsistentRows()
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.items.last?.spacingAfter == 28)
    }

    /// Text selected below a row that goes stays selected, and nothing else becomes so.
    @Test @MainActor func aSelectionBelowADroppedDraftStaysOnItsText() throws {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "m")
        doc.appendStreamingDelta("The answer.\n\n\u{a0}  ")
        for (id, text) in [("n1", "First note"), ("n2", "Second note")] {
            doc.upsertItem(PCodeTranscriptItem(id: id, payload: .note(text: text, tone: .info), spacingAfter: 6))
        }
        let index = try #require(doc.indexOfItem(id: "n1"))
        doc.textSelection.select(PCodeTranscriptSelection(
            anchor: .init(itemIndex: index, utf16Offset: 0), focus: .init(itemIndex: index, utf16Offset: 5)))
        let selected = doc.selectedPlainText()
        #expect(selected == "First")
        doc.finishStreamingMessage()
        #expect(doc.indexOfItem(id: "m-b1") == nil)
        #expect(doc.indexOfItem(id: "n1") == index - 1)
        #expect(doc.selectedPlainText() == selected)
    }

    // MARK: Rows above

    /// A finished call still on its own row folds before an answer lands below it, so nothing
    /// above the answer has a height left to lose.
    @Test(arguments: ["draft", "settled", "whole"]) @MainActor
    func heldCardsFoldBeforeTheAnswerLands(piece: String) throws {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.foldsSections = false
        doc.cardHolds.minimumRunningLookSeconds = 60
        doc.cardHolds.minimumLiveCardSeconds = 60
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Look", isSide: false, runID: "r"), reveal: true)
        for id in ["a", "b"] {
            reducer.apply(
                .toolStarted(callID: id, parentCallID: "", name: "read_file", detail: id, command: "", purpose: ""),
                reveal: true)
            reducer.apply(
                .toolSummary(
                    callID: id, parentCallID: "", name: "read_file", detail: id, command: "", failed: false,
                    elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false),
                reveal: true)
        }
        #expect(doc.items.filter { $0.kind == .tool }.count == 2)
        switch piece {
        case "draft": doc.appendStreamingDelta("The answer ")
        case "settled": doc.appendStreamingDelta("The answer.\n\n")
        default: doc.appendCompleteMessage(id: "m", markdown: "The answer.")
        }
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .prose])
        let answer = try #require(doc.items.last?.id)
        let top = doc.layoutEngine.entries[2].yOffset
        #expect(!doc.items.contains { doc.shrinkHolds.isHolding($0.id) })
        fixture.step(200)
        doc.flushDeferredSettles()
        doc.flushHeldOpenToolFolds()
        #expect(doc.layoutEngine.entries[try #require(doc.indexOfItem(id: answer))].yOffset == top)
    }

    // MARK: How a turn ends

    private static let endings: [String: [PCodeHostEvent]] = [
        "prose": [.message(markdown: "Done, as asked."), .turnEnded(status: .complete)],
        "code": [.message(markdown: "Run:\n\n```sh\nmake\n```"), .turnEnded(status: .complete)],
        "quote": [.message(markdown: "> Quoted words"), .turnEnded(status: .complete)],
        "nothing": [.turnEnded(status: .complete)],
        "note last": [.message(markdown: "Done."), .note("A note"), .turnEnded(status: .complete)],
        "cancelled": [.message(markdown: "Half an ans"), .turnEnded(status: .cancelled)],
        "interrupted": [.turnEnded(status: .interrupted)],
        "failed": [
            .message(markdown: "Half an ans"), .turnEnded(status: .failed, error: "Expired."), .note("Signing in."),
            .note("Signed in."),
        ],
        "failed, then continued": [
            .turnEnded(status: .failed, error: "Expired."), .note("Signing in."),
            .turnStarted(prompt: "", isSide: false, runID: "r2", continuation: .retry),
            .message(markdown: "Done."), .turnEnded(status: .complete),
        ],
        "side question first": [
            .turnStarted(prompt: "Aside?", isSide: true, runID: "s"), .message(markdown: "Aside."),
            .turnEnded(status: .complete), .message(markdown: "Done."), .turnEnded(status: .complete),
        ],
    ]

    /// The rows a turn ends in, watched or read back: copy actions, badges and closing gaps.
    @Test(arguments: endings.keys.sorted()) @MainActor
    func aTurnReadsBackAsItEnded(ending: String) throws {
        let events = [.turnStarted(prompt: "Look", isSide: false, runID: "r")] + (try #require(Self.endings[ending]))
        let live = Fixture(), reloaded = Fixture()
        let liveReducer = PCodeTranscriptEventReducer(documentView: live.doc)
        for event in events { liveReducer.apply(event, reveal: true) }
        reloaded.doc.reloadHistory {
            let reducer = PCodeTranscriptEventReducer(documentView: reloaded.doc)
            for event in events { reducer.apply(event, reveal: false) }
        }
        #expect(live.doc.rawItems.map(\.payload) == reloaded.doc.rawItems.map(\.payload))
        #expect(live.doc.rawItems.map(\.spacingAfter) == reloaded.doc.rawItems.map(\.spacingAfter))
        #expect(live.doc.items.map(\.payload) == reloaded.doc.items.map(\.payload))
        #expect(!live.doc.liveTurn.isStreaming && !reloaded.doc.liveTurn.isStreaming)
        live.expectConsistentRows()
        reloaded.expectConsistentRows()
    }

    @Test @MainActor func onlyAFinishedAnswerCanBeCopied() {
        for (status, copies) in [(PCodePeekTurn.Status.complete, true), (.cancelled, false)] {
            let doc = Fixture().doc
            doc.beginStreamingTurn(prompt: "Explain")
            doc.appendStreamingDelta("Some words.")
            doc.finishStreamingTurn(status: status)
            let offersCopy = doc.items.contains {
                if case .prose(_, _, _, let shows, _, _) = $0.payload { shows } else { false }
            }
            #expect(offersCopy == copies)
        }
    }

    // MARK: History replaced mid-answer

    @Test @MainActor func reloadingMidAnswerForgetsItAndNumbersOn() async throws {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.liveTurn.minimumDraftInterval = 0.1
        doc.beginStreamingTurn(prompt: "Old")
        doc.appendStreamingDelta("Half ")
        doc.appendStreamingDelta("an answer ")
        doc.reloadHistory { doc.beginStreamingTurn(prompt: "Read back", reveal: false) }
        #expect(!doc.liveTurn.isStreaming)
        #expect(!doc.reveals.isActive)
        #expect(doc.items.map(\.id) == ["stream-turn-2-prompt"])
        // The old answer's waiting words come due and belong to nothing.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(doc.items.count == 1)

        doc.appendStreamingDelta("Fresh ")
        #expect(doc.liveTurn.isStreaming)
        #expect(doc.items.map(\.id) == ["stream-turn-2-prompt", "stream-msg-2-b0"])
        fixture.expectConsistentRows()
    }

    @Test @MainActor func replacingHistoryMidAnswerKeepsNumbering() {
        let doc = Fixture().doc
        doc.beginStreamingTurn(prompt: "Old")
        doc.appendStreamingDelta("Half an answer ")
        doc.replaceHostHistory(showThinking: nil) { staging in
            staging.beginStreamingTurn(prompt: "One", reveal: false)
            staging.beginStreamingTurn(prompt: "Two", reveal: false)
        }
        #expect(doc.items.map(\.id) == ["stream-turn-2-prompt", "stream-turn-3-prompt"])
        #expect(!doc.liveTurn.isStreaming)
        doc.beginStreamingTurn(prompt: "Three")
        #expect(doc.items.last?.id == "stream-turn-4-prompt")
    }

    // MARK: Typing out

    @Test @MainActor func eachPaceUncoversRowsItsOwnWay() throws {
        for (pace, swept, queued) in [(PCodeStreamingPaceMode.typed, 1, 2), (.rows, 0, 2), (.off, 0, 0)] {
            let fixture = Fixture(pace: pace)
            let doc = fixture.doc
            doc.setItems([], pinToBottom: true)
            doc.beginStreamingMessage(id: "m")
            doc.appendStreamingDelta("Some words.\n\n```sh\nmake\n```\n\n")
            #expect(doc.items.map(\.kind) == [.prose, .codeBlock])
            #expect(doc.reveals.pendingCount == queued, "\(pace)")
            #expect(fixture.sweepingRows.count == swept, "\(pace)")
            // One row at a time, in order.
            fixture.step()
            if queued > 0 {
                #expect(try #require(doc.reveals.progress(of: "m-b0")) > 0)
                #expect(doc.reveals.progress(of: "m-b1") == 0)
            }
            fixture.step(2000)
            #expect(!doc.reveals.isActive)
            #expect(fixture.sweepingRows.isEmpty)
            #expect(!doc.isDisplayLinkRunningForTesting)
        }
    }

    @Test @MainActor func speedScalesHowFastWordsAreUncovered() throws {
        func progress(speed: CGFloat) throws -> CGFloat {
            let fixture = Fixture()
            fixture.doc.reveals.speedMultiplier = speed
            fixture.doc.setItems([], pinToBottom: true)
            fixture.doc.beginStreamingMessage(id: "m")
            fixture.doc.appendStreamingDelta(String(repeating: "Many words go here. ", count: 30) + "\n\n")
            fixture.step(4)
            return try #require(fixture.doc.reveals.progress(of: "m-b0"))
        }
        let usual = try progress(speed: 1)
        #expect(abs(try progress(speed: 0.5) - usual / 2) < 0.5)
    }

    @Test @MainActor func aNewLookReachesTheRowTypingOut() throws {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.appendStreamingDelta("Some words ")
        fixture.step(60)
        #expect(!fixture.sweepingRows.isEmpty)
        doc.reveals.look.effect = .blurRiseTint
        var params = PCodeRevealEffectParams()
        params.featherWidth = 91
        doc.reveals.look.params = params
        #expect(fixture.sweepingRows.allSatisfy { $0.revealEffect == .blurRiseTint && $0.revealEffectParams == params })
    }

    /// Whatever was typing out when the pane went away is shown in full, without a mask, and
    /// rows arriving meanwhile don't queue up to play later.
    @Test @MainActor func leavingThePaneMidRevealShowsEverything() {
        let fixture = Fixture()
        let doc = fixture.doc
        doc.beginStreamingTurn(prompt: "Explain")
        doc.appendStreamingDelta("Some settled words.\n\nMore ")
        fixture.step(60)
        doc.setPaneActive(false)
        #expect(!doc.reveals.isActive)
        #expect(fixture.sweepingRows.isEmpty)
        doc.appendStreamingDelta("words.\n\nAnother paragraph.\n\nAnd a dra")
        #expect(!doc.reveals.isActive)
        // Nothing is drafted for a pane nobody sees.
        #expect(doc.items.last.map(Self.words) == "Another paragraph.")
        fixture.expectConsistentRows()
    }
}
