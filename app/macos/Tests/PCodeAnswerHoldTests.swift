import AppKit
import Foundation
import Testing
@testable import Pcode

/// Following the bottom stops once the turn's answer reaches the top of the viewport.
extension PCodeTranscriptTests {
    @MainActor private static func holdDoc(height: CGFloat = 300) -> (PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: height)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.following.holdsAtAnswers = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        return (scrollView, doc)
    }

    private static func row(_ id: String, _ payload: PCodeTranscriptItem.Payload) -> PCodeTranscriptItem {
        PCodeTranscriptItem(id: id, payload: payload, spacingAfter: 8)
    }

    private static func prose(_ id: String) -> PCodeTranscriptItem {
        row(id, .prose(markdown: "Text", referenceDefinitions: "", copyMarkdown: nil))
    }

    private static func prompt(_ id: String) -> PCodeTranscriptItem {
        row(id, .prompt(label: "You", text: "Do it", isSide: false))
    }

    private static func tool(_ id: String) -> PCodeTranscriptItem {
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 1, command: "ls", output: "a")
        return row(id, .tool(call, isExpanded: false))
    }

    /// The first row of the streaming answer: where `answerStartsAtTop` measures from.
    @MainActor private static func answerTopOnScreen(_ doc: PCodeTranscriptDocumentView, _ scrollView: PCodeTranscriptScrollView) throws -> CGFloat {
        let start = try #require(PCodeNarration.latestAnswerStart(in: doc.items))
        return doc.layoutEngine.entries[start.index].yOffset - scrollView.contentView.bounds.origin.y
            - scrollView.contentInsets.top
    }

    @Test func latestAnswerStartIsTheTurnsLastMessageWithNoToolAfterIt() {
        let answerStart = PCodeNarration.latestAnswerStart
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
        #expect(abs(top - PCodeScrollFollowing.answerTopMargin) < 1)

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

        let bottomY = PCodeStickyBottomState.bottomOriginY(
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
        doc.showNewDivider(after: .init(prompts: 1, complete: false), scroll: true,
                           preferAnswer: true, previous: previous)
        let top = try Self.answerTopOnScreen(doc, scroll)
        #expect(abs(top - PCodeScrollFollowing.answerTopMargin) < 1)
        #expect(!scroll.returnToPreviousButton.isHidden)
        scroll.returnToPreviousButton.performClick(nil)
        doc.revealNewDivider(rescroll: true)
        #expect(doc.navigationPosition() == previous)
        #expect(scroll.returnToPreviousButton.isHidden)
    }

    @Test @MainActor func unreadReopenAfterHistoryLoadsReturnsToDivider() throws {
        let (scroll, doc) = Self.holdDoc()
        doc.showNewDivider(after: .init(prompts: 1, complete: true), scroll: true, preferAnswer: true)
        var rows = [Self.prompt("p1"), Self.prose("m1-b0"), Self.prompt("p2")]
        rows += (0..<30).map { Self.prose("m2-b\($0)") }
        rows.append(Self.prompt("p3"))
        rows.append(Self.prose("m3-b0"))
        doc.setItems(rows, pinToBottom: true)
        doc.revealNewDivider()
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
        doc.showNewDivider(after: .init(prompts: 1, complete: true), scroll: true, preferAnswer: true)
        let top = try Self.answerTopOnScreen(doc, scroll)
        #expect(abs(top - PCodeScrollFollowing.answerTopMargin) < 1)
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
        #expect(abs(top - PCodeScrollFollowing.answerTopMargin) < 1)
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
        var items: [PCodeTranscriptItem] = [Self.prompt("p1")]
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
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        let doc = scrollView.transcriptDocumentView
        doc.following.holdsAtAnswers = true
        var items: [PCodeTranscriptItem] = [Self.prompt("p1")]
        items += (0..<30).map { Self.row("m1-b\($0)", .prose(markdown: "Answer paragraph \($0) that wraps.", referenceDefinitions: "", copyMarkdown: nil)) }
        doc.setItems(items, pinToBottom: true)
        doc.revealLatestAnswer()

        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        let top = try Self.answerTopOnScreen(doc, scrollView)
        #expect(abs(top - PCodeScrollFollowing.answerTopMargin) < 1)
    }
}
