import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// Which row the live heading stands on.
@MainActor
struct LiveHeadingTests {
    private func prose(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prose(markdown: "Text", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10)
    }

    private func call(_ id: String, running: Bool = false, name: String = "shell") -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: .tool(
                PeekToolCall(
                    id: 1, name: name, detail: "make", failed: false, elapsedSeconds: running ? nil : 1,
                    command: "make", output: "", isRunning: running, startedAt: running ? Date() : nil),
                isExpanded: false),
            spacingAfter: 5)
    }

    private func thought(streaming: Bool) -> TranscriptItem {
        TranscriptItem(
            id: "thought", payload: .thinking(ThinkingPayload(text: "Hm", isStreaming: streaming)), spacingAfter: 8)
    }

    private func placed(_ rows: [TranscriptItem], folds: Bool = true) -> (id: String?, ids: [String]) {
        var rows = ToolGrouper.project(
            rawItems: rows, groupTools: folds, expandedGroupIDs: [], absorbPulses: [:]).items
        let id = LiveHeading.place(in: &rows, folds: folds)
        return (id, rows.map(\.id))
    }

    @Test func itFollowsTheTextUntilThereIsWork() {
        // A pane with nothing in it stays blank.
        #expect(placed([]).ids.isEmpty)
        #expect(placed([prose("a")]).ids == ["a", LiveHeading.rowID])
        #expect(placed([prose("a"), thought(streaming: false)]).ids == ["a", "thought", LiveHeading.rowID])
    }

    @Test func aStreamingThoughtStandsInForIt() {
        let result = placed([prose("a"), thought(streaming: true)])
        #expect(result.id == nil)
        #expect(result.ids == ["a", "thought"])
    }

    @Test func itHeadsTheRunningCalls() {
        #expect(
            placed([prose("a"), call("b", running: true), call("c", running: true)]).ids
                == ["a", LiveHeading.rowID, "b", "c"])
        #expect(placed([prose("a"), call("b"), call("c", running: true)]).ids == ["a", LiveHeading.rowID, "b", "c"])
    }

    @Test func theWorksFirstGroupIsTheHeading() {
        let result = placed([prose("a"), call("b"), call("c"), call("d", running: true)])
        #expect(result.id == "tool-group-b")
        #expect(result.ids == ["a", "tool-group-b", "d"])
    }

    @Test func callsThatDoNotFoldStayAboveIt() {
        let rows = [prose("a"), call("b"), call("c"), call("d", running: true)]
        #expect(placed(rows, folds: false).ids == ["a", "b", "c", "d", LiveHeading.rowID])
        #expect(LiveHeading.hasRunningCall(in: rows))
        #expect(!LiveHeading.hasRunningCall(in: rows + [prose("e")]))
    }

    @Test func earlierWorkIsNotHeadedAgain() {
        let result = placed([call("b"), call("c"), prose("a"), call("d", running: true)])
        #expect(result.id == LiveHeading.rowID)
        #expect(result.ids == ["tool-group-b", "a", LiveHeading.rowID, "d"])
    }

    @Test func itsOwnRowIsNotWork() {
        var rows = [prose("a")]
        _ = LiveHeading.place(in: &rows, folds: true)
        #expect(!Narration.isToolLike(rows[1]))
        guard case .toolGroup(let group) = rows[1].payload else { Issue.record("not a group"); return }
        #expect(group.isLiveHeading)
        #expect(group.plainSummaryText.isEmpty)
    }

    /// A line wider than its host would be centred in it, pushing the spinner off the left.
    @Test func aPhaseTooLongForThePaneStaysInIt() async throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let model = LiveHeadingModel(style: .init(
            typography: TypographySnapshot(
                style: .sansAndMono, size: 60, weight: .regular, codeFamilyAvailable: false, codeFamily: "Menlo"),
            theme: .make(background: .white, foreground: .black)))
        model.show(.init(summary: "12 tools · 3 edits", canExpand: true))
        let phase = LiveHeadingView.phase(of: session) as NSString
        try #require(phase.size(withAttributes: [.font: model.style.font]).width > 160)
        let host = LiveHeadingHost(rootView: AnyView(LiveHeadingView(session: session, model: model)))
        host.sizingOptions = []
        host.frame = CGRect(x: 0, y: 0, width: 160, height: 80)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView?.addSubview(host)
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(model.contentWidth > 0)
        #expect(model.contentWidth <= 160)
    }
}
