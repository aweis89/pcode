import AppKit
import Foundation
import Testing
@testable import Pcode

/// When finished work folds in a transcript on screen: what makes a settled card wait, what
/// lets it go, and what a reader's own choices outlive.
extension PCodeTranscriptTests {
    @MainActor private static func foldingDoc() -> (PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 680, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.autoExpand = []
        doc.cardHolds.minimumRunningLookSeconds = 0
        return (scrollView, doc)
    }

    @MainActor private static func foldingWindow(_ scrollView: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        return window
    }

    private static func foldingProse(_ id: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id, payload: .prose(markdown: "Some text in \(id).", referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
    }

    private static func foldingCall(_ id: String, running: Bool = false) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "read_file", detail: "\(id).swift", failed: false,
                elapsedSeconds: running ? nil : 0.2, command: "", isRunning: running,
                startedAt: running ? Date() : nil), isExpanded: false),
            spacingAfter: 5)
    }

    /// Waits up to two seconds for `done`.
    @MainActor private static func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<80 where !done() { try await Task.sleep(for: .milliseconds(25)) }
    }

    @Test @MainActor func aCardKeptAboveAVisibleAnswerFoldsOnceTheAnswerHasScrolledAway() async throws {
        let (scrollView, doc) = Self.foldingDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.cardHolds.minimumLiveCardSeconds = 0.05
        doc.cardHolds.heldCardRecheckSeconds = 0.05
        doc.setItems(
            [Self.foldingCall("a"), Self.foldingCall("b", running: true)]
                + (0..<60).map { Self.foldingProse("answer-\($0)") },
            pinToBottom: false)
        doc.layoutSubtreeIfNeeded()

        doc.upsertItem(Self.foldingCall("b"), reveal: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(doc.indexOfItem(id: "call-b") != nil)

        let row = try #require(doc.indexOfItem(id: "answer-20"))
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.entries[row].yOffset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Self.waitUntil { doc.indexOfItem(id: "call-b") == nil }
        #expect(doc.items.prefix(2).map(\.id) == ["tool-group-call-a", "answer-0"])
    }

    @Test @MainActor func aWaitingCardFoldsOnlyWhileTheTranscriptIsInAWindow() async throws {
        let (scrollView, doc) = Self.foldingDoc()
        var window = Self.foldingWindow(scrollView)
        defer { window.contentView = nil }
        doc.cardHolds.minimumLiveCardSeconds = 0.15
        doc.setItems([Self.foldingCall("a"), Self.foldingCall("b", running: true)], pinToBottom: true)
        doc.upsertItem(Self.foldingCall("b"), reveal: true)
        window.contentView = nil
        try await Task.sleep(for: .milliseconds(500))
        #expect(doc.items.map(\.id) == ["call-a", "call-b"])

        window = Self.foldingWindow(scrollView)
        try await Self.waitUntil { doc.items.count == 1 }
        #expect(doc.items.map(\.id) == ["tool-group-call-a"])
    }

    @Test @MainActor func leavingTheWindowEndsEveryRunningLook() async throws {
        let (scrollView, doc) = Self.foldingDoc()
        let window = Self.foldingWindow(scrollView)
        doc.cardHolds.minimumRunningLookSeconds = 0.2
        // The card then waits to fold like any other: keep that out of the way.
        doc.cardHolds.minimumLiveCardSeconds = 5
        doc.cardHolds.foldQuietSeconds = 5
        doc.setItems([Self.foldingCall("a")], pinToBottom: true)
        doc.upsertItem(Self.foldingCall("b", running: true), reveal: true)
        doc.upsertItem(Self.foldingCall("b"), reveal: true)
        #expect(doc.item(withID: "call-b").map(PCodeToolGrouper.isActive) == true)
        window.contentView = nil
        #expect(doc.item(withID: "call-b").map(PCodeToolGrouper.isActive) == false)
        // The look's own timer finds nothing left to do.
        let projections = doc.projectionCount
        try await Task.sleep(for: .milliseconds(400))
        #expect(doc.projectionCount == projections)
    }

    @Test @MainActor func reloadedHistoryForgetsHeldCardsAndTheirTimers() async throws {
        let (scrollView, doc) = Self.foldingDoc()
        let window = Self.foldingWindow(scrollView)
        defer { window.contentView = nil }
        doc.cardHolds.minimumRunningLookSeconds = 0.2
        doc.cardHolds.minimumLiveCardSeconds = 0.2
        doc.setItems(
            [Self.foldingCall("a"), Self.foldingCall("b", running: true), Self.foldingCall("c", running: true)],
            pinToBottom: true)
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.upsertItem(Self.foldingCall("b"), reveal: true)
        doc.cardHolds.minimumRunningLookSeconds = 0.2
        doc.upsertItem(Self.foldingCall("c"), reveal: true)
        #expect(doc.items.map(\.id) == ["call-a", "call-b", "call-c"])

        doc.setItems([Self.foldingCall("a"), Self.foldingCall("b"), Self.foldingCall("c", running: true)], pinToBottom: true)
        #expect(doc.items.map(\.id) == ["tool-group-call-a", "call-c"])
        let projections = doc.projectionCount
        try await Task.sleep(for: .milliseconds(500))
        #expect(doc.projectionCount == projections)
        #expect(doc.item(withID: "call-c").map(PCodeToolGrouper.isActive) == true)
    }

    @Test @MainActor func whatTheReaderOpenedOutlivesNewRowsButNotAReload() throws {
        let (scrollView, doc) = Self.foldingDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.cardHolds.minimumLiveCardSeconds = 0
        let job = PCodeTranscriptItem(
            id: "job", payload: .prompt(label: "", text: "Job j1 finished (exit 0)\nAll good", isSide: false),
            spacingAfter: 10, promptSource: "job")
        let rows = [Self.foldingCall("a"), Self.foldingCall("b"), Self.foldingProse("p"), job]
        doc.setItems(rows, pinToBottom: true)
        let group = "tool-group-call-a"
        let jobStartsOpen = try #require(doc.item(withID: "job").map(doc.eventIsExpanded))
        doc.toggleExpansionForAccessibility(id: group)
        doc.toggleEvent(id: "job")

        doc.upsertItem(Self.foldingProse("later"), reveal: true)
        doc.upsertItem(Self.foldingCall("c"), reveal: true)
        doc.upsertItem(Self.foldingCall("d"), reveal: true)
        #expect(doc.isItemExpanded(id: group))
        #expect(doc.indexOfItem(id: "call-a") != nil)
        #expect(doc.indexOfItem(id: "call-c") == nil)
        #expect(doc.item(withID: "job").map(doc.eventIsExpanded) == !jobStartsOpen)

        doc.setItems(rows, pinToBottom: true)
        #expect(!doc.isItemExpanded(id: group))
        #expect(doc.indexOfItem(id: "call-a") == nil)
        #expect(doc.item(withID: "job").map(doc.eventIsExpanded) == jobStartsOpen)
    }
}
