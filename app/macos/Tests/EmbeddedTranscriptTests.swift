import AppKit
import Combine
import Testing
@testable import Pcode

/// A worker's transcript stops at its answer like a session pane's.
@MainActor
struct EmbeddedTranscriptTests {
    private static let report = (0..<40)
        .map { "Paragraph \($0) with enough words to wrap in a narrow card.\n\n" }.joined()

    private func hostView(height: CGFloat) -> EventTranscriptHostView {
        let view = EventTranscriptHostView(
            typography: .shared, theme: .make(background: .black, foreground: .white), typographyTransform: nil)
        view.frame = NSRect(x: 0, y: 0, width: 420, height: height)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func answerTop(_ view: EventTranscriptHostView) throws -> CGFloat {
        let doc = view.scrollView.transcriptDocumentView
        let start = try #require(Narration.latestAnswerStart(in: doc.items))
        return doc.layoutEngine.entries[start.index].yOffset
            - view.scrollView.contentView.bounds.origin.y - view.scrollView.contentInsets.top
    }

    @Test func streamedReportStopsAtItsFirstLine() throws {
        let view = hostView(height: 280)
        let updates = PassthroughSubject<TranscriptFeedUpdate, Never>()
        view.driver.attach(
            TranscriptEventFeed(id: "w", history: { [] }, updates: updates.eraseToAnyPublisher()),
            to: view.scrollView.transcriptDocumentView)
        view.layoutSubtreeIfNeeded()
        updates.send(.event(.textDelta(Self.report, toUser: false)))
        #expect(view.scrollView.transcriptDocumentView.following.isHoldingAnswer)
        #expect(abs(try answerTop(view) - ScrollFollowing.answerTopMargin) < 1)
    }

    @Test func openingAFinishedReportLandsOnItsFirstLine() throws {
        let view = hostView(height: 280)
        view.driver.attach(
            TranscriptEventFeed(
                id: "w", history: { [.textDelta(Self.report, toUser: false)] },
                updates: Empty().eraseToAnyPublisher()),
            to: view.scrollView.transcriptDocumentView)
        view.layoutSubtreeIfNeeded()
        #expect(abs(try answerTop(view) - ScrollFollowing.answerTopMargin) < 1)
    }

    /// A card fitted to its content grows just after the text lands; it must not stay stopped
    /// at an answer that now shows whole.
    @Test func growingUntilEverythingFitsFollowsAgain() throws {
        let view = hostView(height: 120)
        let doc = view.scrollView.transcriptDocumentView
        doc.beginStreamingTurn(prompt: "Report")
        doc.beginStreamingMessage(id: "m")
        for i in 0..<12 { doc.appendStreamingDelta("Paragraph \(i).\n\n") }
        #expect(doc.following.isHoldingAnswer)
        view.frame.size.height = doc.layoutEngine.totalHeight + 1
        view.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .pinnedToBottom)

        // At its height limit, the same answer still stops at its first line.
        for i in 0..<40 { doc.appendStreamingDelta("More \(i).\n\n") }
        #expect(doc.following.isHoldingAnswer)
        #expect(abs(try answerTop(view) - ScrollFollowing.answerTopMargin) < 1)
    }

    @Test func reloadLeavesSomeoneWhoWentPastTheAnswerAtTheBottom() {
        let view = hostView(height: 280)
        let doc = view.scrollView.transcriptDocumentView
        let updates = PassthroughSubject<TranscriptFeedUpdate, Never>()
        view.driver.attach(
            TranscriptEventFeed(
                id: "w", history: { [.message(markdown: Self.report)] }, updates: updates.eraseToAnyPublisher()),
            to: doc)
        view.layoutSubtreeIfNeeded()
        #expect(doc.answerPassedAtBottom == nil)
        doc.scrollToBottomAndPin(byReader: true)
        #expect(doc.answerPassedAtBottom != nil)
        updates.send(.reload)
        view.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .pinnedToBottom)
        #expect(doc.answerPassedAtBottom != nil)
    }
}
