import AppKit
import Foundation
import Testing
@testable import Pcode

/// Once a turn has finished, nothing plays a streaming animation over what it wrote: no
/// reveal waiting below the fold, no glide down through it on returning to the pane.
extension PCodeTranscriptTests {
    @MainActor private static func finishedTurnDoc(
        height: CGFloat = 300
    ) -> (NSWindow, PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: height)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.paceMode = .typed
        doc.setPaneActive(true)
        return (window, scrollView, doc)
    }

    @MainActor private static func distanceFromBottom(_ scrollView: PCodeTranscriptScrollView) -> CGFloat {
        scrollView.transcriptDocumentView.contentDistanceFromBottom(in: scrollView)
    }

    @MainActor private static func scrollToTop(_ scrollView: PCodeTranscriptScrollView) {
        let doc = scrollView.transcriptDocumentView
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.handleBoundsDidChange()
    }

    /// Rows that streamed in below a reader who scrolled up keep their reveals queued while
    /// the turn runs. Finishing the turn completes them, so neither scrolling down nor Jump
    /// to bottom sweeps finished text in again.
    @Test @MainActor func offscreenRevealsCompleteWhenTheTurnFinishes() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        let clip = scrollView.contentView

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<12 { doc.appendStreamingDelta("Opening paragraph \(i) filling the viewport.\n\n") }
        Self.scrollToTop(scrollView)
        for i in 0..<20 { doc.appendStreamingDelta("Paragraph \(i) arriving below the fold.\n\n") }

        // Still streaming: what is out of sight waits for the reader, as before.
        for _ in 0..<240 where doc.isDisplayLinkRunningForTesting {
            doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        }
        #expect(doc.liveTurn.isStreaming)
        #expect(!doc.isDisplayLinkRunningForTesting)
        #expect(doc.pendingRevealCount > 0)

        doc.finishStreamingTurn(status: .complete)
        #expect(!doc.liveTurn.isStreaming)
        #expect(doc.pendingRevealCount == 0)
        #expect(!doc.isStreamingAnimationActive)

        // Scrolling down to the rows that were queued does not play them.
        let bottomY = PCodeStickyBottomState.bottomOriginY(
            documentHeight: doc.frame.height, clipHeight: clip.bounds.height,
            topInset: scrollView.contentInsets.top, bottomInset: scrollView.contentInsets.bottom)
        clip.scroll(to: CGPoint(x: 0, y: bottomY - 200))
        scrollView.reflectScrolledClipView(clip)
        doc.handleBoundsDidChange()
        doc.wakeRevealIfVisible()
        #expect(doc.pendingRevealCount == 0)
        #expect(!doc.isDisplayLinkRunningForTesting)
        let masked = doc.subviews.compactMap { $0 as? any PCodeTranscriptRowHosting }
            .filter { $0.primaryTextView?.inkSweepFrontier != nil || $0.layer?.mask != nil }
        #expect(masked.isEmpty)

        // Nor does Jump to bottom.
        doc.scrollToBottomAndPin(byReader: true)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(doc.pendingRevealCount == 0)
        #expect(!doc.isStreamingAnimationActive)
        #expect(!doc.isDisplayLinkRunningForTesting)
    }

    /// A row arriving below a scrolled-up reader with no turn running is never queued; one
    /// arriving where the view follows the bottom still reveals.
    @Test @MainActor func rowsArrivingAfterTheTurnOnlyRevealWhereTheReaderIsLooking() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<30 { doc.appendStreamingDelta("Paragraph \(i) of the answer.\n\n") }
        doc.finishStreamingTurn(status: .complete)
        for _ in 0..<600 where doc.isStreamingAnimationActive {
            doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        }
        #expect(!doc.isStreamingAnimationActive)

        func note(_ id: String) -> PCodeTranscriptItem {
            PCodeTranscriptItem(
                id: id, payload: .prose(markdown: "Added later.", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 8)
        }
        Self.scrollToTop(scrollView)
        doc.upsertItem(note("note-unseen"), reveal: true)
        #expect(doc.pendingRevealCount == 0)
        #expect(!doc.isStreamingAnimationActive)

        // Following the bottom: the row lands in view at once (no glide) and reveals there.
        doc.scrollToBottomAndPin(byReader: true)
        doc.upsertItem(note("note-seen"), reveal: true)
        #expect(doc.revealProgressForTesting(itemID: "note-seen") != nil)
        #expect(!doc.isResumeGlideActive)
        #expect(Self.distanceFromBottom(scrollView) <= 1)
    }

    /// Returning to a pane whose turn finished while away lands on the bottom at once.
    @Test @MainActor func returningToAPaneAfterTheTurnFinishedLandsAtOnce() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        doc.resumingDwellDuration = 5

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<25 { doc.appendStreamingDelta("Paragraph \(i) seen arriving.\n\n") }
        doc.setPaneActive(false)
        for i in 0..<20 { doc.appendStreamingDelta("Paragraph \(i) arriving while away.\n\n") }
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.stickyBottom.mode == .pausedAway)
        #expect(doc.hasUnreadStreamingContent)
        #expect(scrollView.isJumpToBottomVisible)
        #expect(Self.distanceFromBottom(scrollView) > 100)

        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(Self.distanceFromBottom(scrollView) <= 1)
        #expect(!doc.isResumeGlideActive)
        #expect(!doc.isStreamingAnimationActive)
        #expect(!doc.isDisplayLinkRunningForTesting)
        #expect(!doc.hasUnreadStreamingContent)
        #expect(!scrollView.isJumpToBottomVisible)
    }

    /// The same return while the turn is still running keeps the dwell and the glide.
    @Test @MainActor func returningToAPaneMidTurnStillDwellsAndGlides() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        let clip = scrollView.contentView
        doc.resumingDwellDuration = 5

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<25 { doc.appendStreamingDelta("Paragraph \(i) seen arriving.\n\n") }
        doc.setPaneActive(false)
        let frozenY = clip.bounds.origin.y
        for i in 0..<20 { doc.appendStreamingDelta("Paragraph \(i) arriving while away.\n\n") }

        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)
        #expect(abs(clip.bounds.origin.y - frozenY) < 0.5)
        #expect(scrollView.isJumpToBottomVisible)

        doc.completeResumingDwellIfNeeded()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(doc.isResumeGlideActive)
        #expect(Self.distanceFromBottom(scrollView) > 100)
    }

    /// A turn that finishes during the dwell leaves nothing to follow: the dwell ends on the
    /// bottom rather than starting a glide.
    @Test @MainActor func turnFinishingDuringTheDwellLandsWithoutAGlide() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        doc.resumingDwellDuration = 5

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<25 { doc.appendStreamingDelta("Paragraph \(i) seen arriving.\n\n") }
        doc.setPaneActive(false)
        for i in 0..<20 { doc.appendStreamingDelta("Paragraph \(i) arriving while away.\n\n") }
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)

        doc.finishStreamingTurn(status: .complete)
        doc.completeResumingDwellIfNeeded()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!doc.isResumeGlideActive)
        #expect(!doc.isStreamingAnimationActive)
        #expect(Self.distanceFromBottom(scrollView) <= 1)
        #expect(!scrollView.isJumpToBottomVisible)
    }

    /// With the answer hold on, the return lands where the glide would have stopped: the
    /// answer's first line at the top, the rest below it behind the pill.
    @Test @MainActor func returningAfterTheTurnFinishedLandsOnTheAnswerTop() throws {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        doc.holdsAtAnswers = true
        doc.resumingDwellDuration = 5

        doc.beginStreamingTurn(prompt: "Explain")
        doc.setPaneActive(false)
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n") }
        doc.finishStreamingTurn(status: .complete)

        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        #expect(!doc.isStreamingAnimationActive)
        let start = try #require(PCodeNarration.latestAnswerStart(in: doc.items))
        let top = doc.layoutEngine.entries[start.index].yOffset - scrollView.contentView.bounds.origin.y
            - scrollView.contentInsets.top
        #expect(abs(top - PCodeTranscriptDocumentView.answerHoldTopMargin) < 1)
        #expect(doc.hasUnreadStreamingContent)
        #expect(scrollView.isJumpToBottomVisible)
    }

    /// Growth under a pinned view glides only while a turn streams; afterwards the view
    /// settles on the new bottom without one.
    @Test @MainActor func pinnedGrowthAfterTheTurnSettlesWithoutAGlide() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        doc.paceMode = .off

        func block(_ id: String) -> PCodeTranscriptItem {
            let text = (0..<12).map { "Line \($0) of a tall block." }.joined(separator: "\n\n")
            return PCodeTranscriptItem(
                id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 8)
        }
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<25 { doc.appendStreamingDelta("Paragraph \(i) of the answer.\n\n") }
        #expect(doc.isStreamingAnimationActive)
        doc.finishStreamingTurn(status: .complete)
        // The glide in flight when the turn ended still lands.
        for _ in 0..<600 where doc.isStreamingAnimationActive {
            doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        }
        #expect(Self.distanceFromBottom(scrollView) <= 1)

        doc.upsertItem(block("after-turn"), reveal: false)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!doc.isStreamingAnimationActive)
        #expect(Self.distanceFromBottom(scrollView) <= 1)
    }

    /// History replay and a conversation reset end with no turn streaming; a turn caught up
    /// on without its end, or still running under a side turn that finished, counts as one.
    @Test @MainActor func turnStreamingStateFollowsTheTurn() {
        let (window, _, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        #expect(!doc.liveTurn.isStreaming)

        doc.reloadHistory {
            doc.beginStreamingTurn(prompt: "Old", forcePin: false, reveal: false)
            doc.appendCompleteMessage(id: "old-1", markdown: "Done.", reveal: false)
            doc.finishStreamingTurn(status: .complete, reveal: false)
            doc.beginStreamingTurn(prompt: "Cut off", forcePin: false, reveal: false)
        }
        #expect(!doc.liveTurn.isStreaming)

        // Catch-up on a running turn: started, not finished.
        doc.beginStreamingTurn(prompt: "Running", forcePin: false, reveal: false)
        #expect(doc.liveTurn.isStreaming)

        // A side turn ending under it leaves the main turn streaming: its tool rows arrive
        // by upsert and would not set the flag again.
        doc.beginStreamingTurn(prompt: "Aside", isSide: true, forcePin: false)
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.liveTurn.isStreaming)
        doc.finishStreamingTurn(status: .complete)
        #expect(!doc.liveTurn.isStreaming)

        // A side turn on its own ends as any turn does.
        doc.beginStreamingTurn(prompt: "Aside", isSide: true, forcePin: false)
        doc.finishStreamingTurn(status: .complete)
        #expect(!doc.liveTurn.isStreaming)
        doc.beginStreamingTurn(prompt: "Running", forcePin: false)
        #expect(doc.liveTurn.isStreaming)

        doc.setItems([], pinToBottom: true)
        #expect(!doc.liveTurn.isStreaming)
    }

    /// A row visibly sweeping in when the turn ends finishes normally, while rows out of sight
    /// below the fold complete right away instead of waiting for a later scroll.
    @Test @MainActor func visibleRevealFinishesWhileUnseenOnesCompleteWhenTurnEnds() throws {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        doc.appendStreamingDelta("Visible opening paragraph.\n\n")
        doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        Self.scrollToTop(scrollView)
        for i in 0..<25 { doc.appendStreamingDelta("Offscreen paragraph \(i) below the fold.\n\n") }

        let visibleID = try #require(doc.items.first { $0.id.hasPrefix("msg-1") }?.id)
        let lastID = try #require(doc.items.last?.id)
        #expect(doc.revealProgressForTesting(itemID: visibleID) != nil)
        #expect(doc.revealProgressForTesting(itemID: lastID) != nil)

        doc.finishStreamingTurn(status: .complete)
        #expect(doc.revealProgressForTesting(itemID: visibleID) != nil)
        #expect(doc.revealProgressForTesting(itemID: lastID) == nil)

        for _ in 0..<240 where doc.isDisplayLinkRunningForTesting {
            doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        }
        #expect(doc.pendingRevealCount == 0)
        #expect(!doc.isStreamingAnimationActive)
    }

    /// Leaving a window lands any glide in flight, so re-attaching after the turn ended does
    /// not restart the display link to play it back, and the view is not left short.
    @Test @MainActor func detachingFromWindowDropsAnInFlightGlide() {
        let (window, scrollView, doc) = Self.finishedTurnDoc()
        defer { window.contentView = nil }
        doc.paceMode = .off

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<25 { doc.appendStreamingDelta("Paragraph \(i) starting a glide.\n\n") }
        #expect(doc.isStreamingAnimationActive)

        window.contentView = nil
        doc.finishStreamingTurn(status: .complete)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        #expect(!doc.isStreamingAnimationActive)
        #expect(!doc.isDisplayLinkRunningForTesting)
        #expect(abs(Self.distanceFromBottom(scrollView)) <= 1)
    }
}
