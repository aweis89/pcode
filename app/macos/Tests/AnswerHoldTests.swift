import AppKit
import Foundation
import Testing
@testable import Pcode

/// Following the bottom stops once the turn's answer reaches the top of the viewport.
extension TranscriptTests {
    @MainActor private static func holdDoc(height: CGFloat = 300) -> (TranscriptScrollView, TranscriptDocumentView) {
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: height)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.following.holdsAtAnswers = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        return (scrollView, doc)
    }

    private static func row(_ id: String, _ payload: TranscriptItem.Payload) -> TranscriptItem {
        TranscriptItem(id: id, payload: payload, spacingAfter: 8)
    }

    private static func prose(_ id: String) -> TranscriptItem {
        row(id, .prose(markdown: "Text", referenceDefinitions: "", copyMarkdown: nil))
    }

    private static func prompt(_ id: String) -> TranscriptItem {
        row(id, .prompt(label: "You", text: "Do it", isSide: false))
    }

    private static func tool(_ id: String) -> TranscriptItem {
        let call = PeekToolCall(
            id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 1, command: "ls", output: "a")
        return row(id, .tool(call, isExpanded: false))
    }

    /// The first row of the streaming answer: where `answerStartsAtTop` measures from.
    @MainActor private static func answerTopOnScreen(_ doc: TranscriptDocumentView, _ scrollView: TranscriptScrollView) throws -> CGFloat {
        let start = try #require(Narration.latestAnswerStart(in: doc.items))
        return doc.layoutEngine.entries[start.index].yOffset - scrollView.contentView.bounds.origin.y
            - scrollView.contentInsets.top
    }

    @Test func latestAnswerStartIsTheTurnsLastMessageWithNoToolAfterIt() {
        let answerStart = Narration.latestAnswerStart
        // Final message after tools: its first row, skipping its trailing actions row.
        let finished = [
            Self.prompt("p1"), Self.prose("m1-b0"), Self.tool("t1"),
            Self.prose("m2-b0"), Self.prose("m2-b1"), Self.row("m2-actions", .answerActions(copyMarkdown: "x")),
        ]
        #expect(answerStart(finished)?.messageID == "m2")
        #expect(answerStart(finished)?.index == 3)
        // A tool after the last message makes it narration: no answer yet.
        #expect(answerStart(finished + [Self.prompt("p2"), Self.prose("m3-b0"), Self.tool("t2")]) == nil)
        // Never reaches back past the turn's prompt.
        #expect(answerStart(finished + [Self.prompt("p2")]) == nil)
    }

    @Test @MainActor func followingStopsWithTheAnswerAtTheTop() throws {
        let (scrollView, doc) = Self.holdDoc()
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 {
            doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n")
        }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        let top = try Self.answerTopOnScreen(doc, scrollView)
        #expect(abs(top - ScrollFollowing.answerTopMargin) < 1)

        // More streams in below without moving the answer.
        let heldY = scrollView.contentView.bounds.origin.y
        for i in 0..<10 { doc.appendStreamingDelta("More \(i).\n\n") }
        #expect(abs(scrollView.contentView.bounds.origin.y - heldY) < 0.5)
    }

    /// Scrolling down to keep reading never carries the reader past the rest of the answer;
    /// reaching the bottom follows again, and the same answer does not hold twice.
    @Test @MainActor func readerScrollingDownReadsOnAndRepinsAtTheBottom() {
        let (scrollView, doc) = Self.holdDoc()
        let clip = scrollView.contentView
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        #expect(doc.following.mode == .userScrolledUp)

        let readingY = clip.bounds.origin.y + 40
        doc.handleWillStartLiveScroll()
        clip.scroll(to: CGPoint(x: 0, y: readingY))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()
        for i in 0..<5 { doc.appendStreamingDelta("More \(i).\n\n") }
        #expect(doc.following.mode == .userScrolledUp)
        #expect(abs(clip.bounds.origin.y - readingY) < 0.5)

        let bottomY = StickyBottomState.bottomOriginY(
            documentHeight: doc.frame.height, clipHeight: clip.bounds.height,
            topInset: scrollView.contentInsets.top, bottomInset: scrollView.contentInsets.bottom)
        clip.scroll(to: CGPoint(x: 0, y: bottomY))
        doc.handleBoundsDidChange()
        #expect(doc.following.mode == .pinnedToBottom)
        for i in 0..<10 { doc.appendStreamingDelta("Even more \(i).\n\n") }
        #expect(doc.following.mode == .pinnedToBottom)
    }

    /// Once the reader has scrolled, a tool call after the answer leaves the view to them.
    @Test @MainActor func toolCallAfterTheReaderScrolledDoesNotMoveTheView() {
        let (scrollView, doc) = Self.holdDoc()
        let clip = scrollView.contentView
        doc.demoteNotes = false
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        doc.finishStreamingMessage()
        let readingY = clip.bounds.origin.y + 20
        doc.handleWillStartLiveScroll()
        clip.scroll(to: CGPoint(x: 0, y: readingY))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()

        doc.upsertItem(Self.tool("call-1"))
        #expect(doc.following.mode == .userScrolledUp)
        #expect(abs(clip.bounds.origin.y - readingY) < 0.5)
    }

    @Test @MainActor func scrollingUpFromAHeldAnswerIsAnOrdinaryScrollUp() {
        let (scrollView, doc) = Self.holdDoc()
        let clip = scrollView.contentView
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        let heldY = clip.bounds.origin.y

        clip.scroll(to: CGPoint(x: 0, y: heldY - 30))
        doc.handleBoundsDidChange()
        clip.scroll(to: CGPoint(x: 0, y: heldY + 30))
        doc.handleBoundsDidChange()
        #expect(doc.following.mode == .userScrolledUp)
    }

    /// A tool call after the held message makes it narration, folded or not: follow again.
    @Test @MainActor func toolCallAfterAHeldAnswerResumesFollowing() {
        for demote in [true, false] {
            let (_, doc) = Self.holdDoc()
            doc.demoteNotes = demote
            doc.beginStreamingTurn(prompt: "Explain")
            doc.beginStreamingMessage(id: "msg-1")
            for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
            doc.finishStreamingMessage()
            #expect(doc.following.mode == .userScrolledUp)

            doc.upsertItem(Self.tool("call-1"))
            #expect(doc.following.mode == .pinnedToBottom, "demoteNotes: \(demote)")
        }
    }

    /// `message_user` text is never narration, so the reader keeps their place in a long one.
    @Test @MainActor func toolCallAfterAHeldMessageToTheUserKeepsTheHold() {
        let (scrollView, doc) = Self.holdDoc()
        doc.demoteNotes = true
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "host-told-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        doc.finishStreamingMessage()
        #expect(doc.following.mode == .userScrolledUp)
        let heldY = scrollView.contentView.bounds.origin.y

        doc.upsertItem(Self.tool("call-1"))
        #expect(doc.following.mode == .userScrolledUp)
        #expect(abs(scrollView.contentView.bounds.origin.y - heldY) < 0.5)
    }

    /// How far below the viewport's top a row is.
    @MainActor private static func topOnScreen(
        _ id: String, _ doc: TranscriptDocumentView, _ scrollView: TranscriptScrollView
    ) throws -> CGFloat {
        let index = try #require(doc.indexOfItem(id: id))
        return doc.layoutEngine.entries[index].yOffset - scrollView.contentView.bounds.minY
            - scrollView.contentInsets.top
    }

    /// Following goes past the notes on the way and stops with room above the answer for the
    /// row its work folds into, which takes that room without moving the answer.
    @Test(arguments: [1, 12], [CGFloat(0), 60]) @MainActor
    func followingStopsUnderTheWorkedRow(calls: Int, inset: CGFloat) throws {
        let (scrollView, doc) = Self.holdDoc(height: 400)
        doc.foldsFinishedWork = true
        doc.groupTools = true
        doc.setItems((0..<20).map { Self.prose("old-\($0)") }, pinToBottom: true)
        scrollView.topContentInset = inset
        doc.beginStreamingTurn(prompt: "Fix it")
        doc.beginStreamingMessage(id: "note")
        doc.appendStreamingDelta("Looking at it first.\n\n")
        doc.finishStreamingMessage()
        doc.upsertItem(Self.row("info", .note(text: "Saved", tone: .info)))
        for index in 0..<calls { doc.upsertItem(Self.tool("call-\(index)")) }
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.following.isHoldingAnswer)
        let held = try Self.topOnScreen("msg-1-b0", doc, scrollView)
        #expect(abs(held - ScrollFollowing.answerTopMargin - TurnWork.room) < 1)

        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        let work = try #require(doc.items.first { $0.id.hasPrefix(WorkSection.idPrefix) })
        #expect(abs(try Self.topOnScreen(work.id, doc, scrollView) - ScrollFollowing.answerTopMargin) < 1)
        #expect(abs(try Self.topOnScreen("msg-1-b0", doc, scrollView) - held) < 0.5)
        #expect(doc.items.contains { $0.id == "note-b0" })
    }

    /// The reader who moved to look at the work keeps it.
    @Test @MainActor func workTheReaderScrolledToStaysOpenWhenTheTurnEnds() throws {
        let (scrollView, doc) = Self.holdDoc()
        doc.foldsFinishedWork = true
        doc.groupTools = true
        doc.beginStreamingTurn(prompt: "Fix it")
        doc.beginStreamingMessage(id: "note")
        doc.appendStreamingDelta("Looking at it first.\n\n")
        doc.finishStreamingMessage()
        doc.upsertItem(Self.tool("call-1"))
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        let clip = scrollView.contentView
        doc.handleWillStartLiveScroll()
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY - 6))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()
        let rows = doc.items.map(\.id), y = clip.bounds.minY
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id).starts(with: rows.prefix(3)))
        #expect(abs(clip.bounds.minY - y) < 0.5)
    }

    /// A finished answer opens under its "Worked for" row too.
    @Test @MainActor func revealLatestAnswerShowsTheWorkedRow() throws {
        let (scrollView, doc) = Self.holdDoc()
        doc.foldsFinishedWork = true
        doc.groupTools = true
        var items = [Self.prompt("p1"), Self.prose("note-b0"),
                     Self.row("info", .note(text: "Saved", tone: .info)), Self.tool("call-1")]
        items += (0..<30).map { Self.prose("m1-b\($0)") }
        items.append(Self.row("m1-actions", .answerActions(copyMarkdown: "x")))
        doc.setItems(items, pinToBottom: true)
        doc.revealLatestAnswer()
        scrollView.layoutSubtreeIfNeeded()
        let work = try #require(doc.items.first { $0.id.hasPrefix(WorkSection.idPrefix) })
        #expect(abs(try Self.topOnScreen(work.id, doc, scrollView) - ScrollFollowing.answerTopMargin) < 1)
    }

    @Test func onlyWorkRightAboveAnAnswerCounts() {
        func follows(_ above: [TranscriptItem]) -> Bool {
            Narration.followsWork(above.count, in: above + [Self.prose("m-b0")])
        }
        let thought = Self.row("think", .thinking(.init(text: "Hm")))
        #expect(follows([Self.prompt("p"), Self.tool("t")]))
        #expect(follows([Self.prompt("p"), Self.tool("t"), thought]))
        #expect(!follows([Self.prompt("p")]))
        #expect(!follows([Self.prompt("p"), thought]))
        #expect(!follows([Self.prompt("p"), Self.tool("t"), Self.prompt("steer")]))
        // A progress note right above the answer folds with the work above it.
        #expect(!follows([Self.prompt("p"), Self.tool("t"), Self.prose("note-b0")]))
        #expect(!follows([Self.prompt("p"), Self.tool("t"), Self.prose("host-told-1-b0")]))
        // A finished job that opened a turn of its own: the work above is the last turn's.
        let wake = TranscriptItem(
            id: "wake", payload: .prompt(label: "", text: "Done", isSide: false),
            isMainTurnPrompt: true, promptSource: "event_group")
        #expect(!follows([Self.prompt("p"), Self.tool("t"), Self.prose("a-b0"), wake]))
        #expect(!follows([Self.prompt("p"), Self.tool("t"), Self.row("n", .note(text: "Broke", tone: .error))]))
    }

    @Test @MainActor func holdIsOffUnlessEnabled() {
        let (_, doc) = Self.holdDoc()
        doc.following.holdsAtAnswers = false
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        #expect(doc.following.mode == .pinnedToBottom)
    }

    @Test @MainActor func unreadReopenReturnsToSavedViewport() throws {
        let (scroll, doc) = Self.holdDoc()
        var rows = [Self.prompt("p1")]
        rows += (0..<40).map { Self.prose("m1-b\($0)") }
        rows.append(Self.prompt("p2"))
        rows += (0..<40).map { Self.prose("m2-b\($0)") }
        doc.setItems(rows, pinToBottom: true)
        doc.reconcilePromptTurnIDs(["first", "second"])
        #expect(doc.scrollToTurn("first", offset: 55))
        let previous = try #require(doc.navigationPosition(snapshotBottom: true))
        doc.showUnread(after: .init(prompts: 1, complete: false), scroll: true,
                           preferAnswer: true, previous: previous)
        let top = try Self.answerTopOnScreen(doc, scroll)
        #expect(abs(top - ScrollFollowing.answerTopMargin) < 1)
        #expect(!scroll.returnToPreviousButton.isHidden)
        scroll.returnToPreviousButton.performClick(nil)
        doc.revealUnread(rescroll: true)
        #expect(doc.navigationPosition() == previous)
        #expect(scroll.returnToPreviousButton.isHidden)
    }

    @Test @MainActor func unreadReopenAfterHistoryLoadsReturnsToDivider() throws {
        let (scroll, doc) = Self.holdDoc()
        doc.showUnread(after: .init(prompts: 1, complete: true), scroll: true, preferAnswer: true)
        var rows = [Self.prompt("p1"), Self.prose("m1-b0"), Self.prompt("p2")]
        rows += (0..<30).map { Self.prose("m2-b\($0)") }
        rows.append(Self.prompt("p3"))
        rows.append(Self.prose("m3-b0"))
        doc.setItems(rows, pinToBottom: true)
        doc.revealUnread()
        #expect(doc.following.mode == .pinnedToBottom)
        #expect(!scroll.returnToPreviousButton.isHidden)
        let bottom = scroll.contentView.bounds.minY
        doc.returnToPreviousPosition()
        #expect(scroll.contentView.bounds.minY < bottom - 100)
        #expect(scroll.returnToPreviousButton.isHidden)
    }

    @Test @MainActor func unreadReopenWithoutResolvableDividerStillShowsAnswer() throws {
        let (scroll, doc) = Self.holdDoc()
        let rows = [Self.prompt("p1")] + (0..<40).map { Self.prose("m1-b\($0)") }
        doc.setItems(rows, pinToBottom: true)
        doc.showUnread(after: .init(prompts: 1, complete: true), scroll: true, preferAnswer: true)
        let top = try Self.answerTopOnScreen(doc, scroll)
        #expect(abs(top - ScrollFollowing.answerTopMargin) < 1)
        #expect(scroll.returnToPreviousButton.isHidden)
    }

    @Test @MainActor func revealLatestAnswerPutsALongAnswerAtTheTop() throws {
        let (scrollView, doc) = Self.holdDoc()
        var items = (0..<30).map { Self.row("old-\($0)", .prose(markdown: "Earlier line \($0)", referenceDefinitions: "", copyMarkdown: nil)) }
        items.append(Self.prompt("p1"))
        items += (0..<30).map { Self.row("m1-b\($0)", .prose(markdown: "Answer paragraph \($0) that wraps.", referenceDefinitions: "", copyMarkdown: nil)) }
        doc.setItems(items, pinToBottom: true)
        doc.scrollToBottomAndPin()
        #expect(doc.following.mode == .pinnedToBottom)
        doc.revealLatestAnswer()
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        let top = try Self.answerTopOnScreen(doc, scrollView)
        #expect(abs(top - ScrollFollowing.answerTopMargin) < 1)
    }

    @Test @MainActor func revealLatestAnswerStaysAtTheBottomWhenTheAnswerFits() {
        let (scrollView, doc) = Self.holdDoc()
        var items = (0..<30).map { Self.row("old-\($0)", .prose(markdown: "Earlier line \($0)", referenceDefinitions: "", copyMarkdown: nil)) }
        items.append(Self.prompt("p1"))
        items.append(Self.prose("m1-b0"))
        doc.setItems(items, pinToBottom: true)
        doc.revealLatestAnswer()
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .pinnedToBottom)
    }

    /// A reader scrolled up in a pane keeps their place when it is peeked.
    @Test @MainActor func revealLatestAnswerLeavesAScrolledUpReaderAlone() {
        let (scrollView, doc) = Self.holdDoc()
        var items: [TranscriptItem] = [Self.prompt("p1")]
        items += (0..<30).map { Self.row("m1-b\($0)", .prose(markdown: "Answer paragraph \($0) that wraps.", referenceDefinitions: "", copyMarkdown: nil)) }
        doc.setItems(items, pinToBottom: true)
        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: 50))
        doc.handleBoundsDidChange()
        doc.revealLatestAnswer()
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(clip.bounds.origin.y - 50) < 0.5)
    }

    @Test @MainActor func revealLatestAnswerWaitsForTheViewportToHaveASize() throws {
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        let doc = scrollView.transcriptDocumentView
        doc.following.holdsAtAnswers = true
        var items: [TranscriptItem] = [Self.prompt("p1")]
        items += (0..<30).map { Self.row("m1-b\($0)", .prose(markdown: "Answer paragraph \($0) that wraps.", referenceDefinitions: "", copyMarkdown: nil)) }
        doc.setItems(items, pinToBottom: true)
        doc.revealLatestAnswer()

        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        let top = try Self.answerTopOnScreen(doc, scrollView)
        #expect(abs(top - ScrollFollowing.answerTopMargin) < 1)
    }
}
