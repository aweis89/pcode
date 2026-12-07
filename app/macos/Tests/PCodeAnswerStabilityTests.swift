import AppKit
import Foundation
import Testing
@testable import Ghostty

/// Hard rule: answer text on screen never moves up because a row above it shrank on its own.
extension PCodeTranscriptTests {
    @MainActor private static func stabilityDoc() -> (PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = false
        doc.demoteNotes = false
        doc.minimumLiveCardSeconds = 0
        return (scrollView, doc)
    }

    private static func prose(_ id: String, _ text: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id,
            payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
    }

    private static func liveShell(running: Bool) -> PCodePeekToolCall {
        PCodePeekToolCall(
            id: 1, name: "shell", detail: "make test", failed: false,
            elapsedSeconds: running ? nil : 3, command: "make test",
            output: "compiling a\ncompiling b", isRunning: running,
            startedAt: running ? Date(timeIntervalSinceNow: -60) : nil)
    }

    /// Where an item sits on screen (document offset minus the scroll origin).
    @MainActor private static func screenY(_ id: String, _ doc: PCodeTranscriptDocumentView, _ scrollView: PCodeTranscriptScrollView) -> CGFloat? {
        guard let idx = doc.indexOfItem(id: id) else { return nil }
        return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
    }

    @Test @MainActor func answerBelowAShrinkingRowNeverMovesUp() {
        let (scrollView, doc) = Self.stabilityDoc()
        var items = (0..<20).map { Self.prose("filler-\($0)", "Earlier paragraph \($0) with enough text to take some room.") }
        items.append(PCodeTranscriptItem(id: "call-t", payload: .tool(Self.liveShell(running: true), isExpanded: false), spacingAfter: 5))
        items.append(Self.prose("answer", "The build passed and the tests are green."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        guard let toolIdx = doc.indexOfItem(id: "call-t") else {
            Issue.record("Expected tool row")
            return
        }
        let liveHeight = doc.layoutEngine.entries[toolIdx].height
        let answerY = Self.screenY("answer", doc, scrollView)

        // The row settles to one line while the answer below it is on screen: it keeps its
        // height, and the answer stays exactly where it was.
        doc.upsertItem(PCodeTranscriptItem(id: "call-t", payload: .tool(Self.liveShell(running: false), isExpanded: false), spacingAfter: 5))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.isHoldingShrink(id: "call-t"))
        #expect(doc.layoutEngine.entries[toolIdx].height == liveHeight)
        if let answerY, let after = Self.screenY("answer", doc, scrollView) {
            #expect(after >= answerY - 0.5)
        }

        // Once new content pushes it off the top, it shrinks there, out of sight: what is on
        // screen doesn't move, and the view stays at the bottom.
        for n in 0..<20 {
            doc.upsertItem(Self.prose("after-\(n)", "Later paragraph \(n) that keeps the view following the bottom."))
        }
        doc.layoutSubtreeIfNeeded()
        let lastY = Self.screenY("after-19", doc, scrollView)
        doc.layoutSubtreeIfNeeded()
        #expect(!doc.isHoldingShrink(id: "call-t"))
        if let idx = doc.indexOfItem(id: "call-t") {
            #expect(doc.layoutEngine.entries[idx].height < liveHeight)
        }
        if let lastY, let after = Self.screenY("after-19", doc, scrollView) {
            #expect(abs(after - lastY) < 0.5)
        }
    }

    @Test @MainActor func readerCollapsingARowAboveAnAnswerIsNotHeld() {
        let (_, doc) = Self.stabilityDoc()
        let settled = PCodePeekToolCall(
            id: 1, name: "shell", detail: "make test", failed: false, elapsedSeconds: 3,
            command: "make test", output: (1...12).map { "line \($0)" }.joined(separator: "\n"))
        doc.setItems([
            PCodeTranscriptItem(id: "call-t", payload: .tool(settled, isExpanded: false), spacingAfter: 5),
            Self.prose("answer", "Done."),
        ], pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let collapsedHeight = doc.layoutEngine.entries[0].height
        doc.toggleExpansionForAccessibility(id: "call-t")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.layoutEngine.entries[0].height > collapsedHeight)
        doc.toggleExpansionForAccessibility(id: "call-t")
        doc.layoutSubtreeIfNeeded()
        #expect(!doc.isHoldingShrink(id: "call-t"))
        #expect(abs(doc.layoutEngine.entries[0].height - collapsedHeight) < 0.5)
    }

    @Test @MainActor func foldedJobWaitNeverMovesTheAnswerUp() {
        let (scrollView, doc) = Self.stabilityDoc()
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Build", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "building app · make build", command: "make build", purpose: "building app"), reveal: false)
        reducer.apply(.toolSummary(
            callID: "bg1", parentCallID: "", name: "shell",
            detail: "building app · make build → j13 · still running", command: "make build",
            failed: false, elapsedSeconds: 0.02, error: "",
            result: "[j13 · running · pid 100 · 2ms] Started in the background.\nCommand: make build",
            isBackgroundJob: true), reveal: false)
        reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j13", command: "make build", purpose: "building app"), reveal: false)
        reducer.apply(.commandOutput(callID: "w1", command: "make build", output: "compiling a\ncompiling b"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        reducer.apply(.toolSummary(
            callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j13 · exit 0", command: "make build",
            failed: false, elapsedSeconds: 4, error: "", result: "compiling b\n[j13 · exit 0 · 4s]",
            isBackgroundJob: false, exitCode: 0), reveal: false)
        reducer.apply(.message(markdown: "The build finished cleanly."), reveal: false)
        doc.layoutSubtreeIfNeeded()
        guard let answerID = doc.items.last(where: { $0.kind == .prose })?.id,
              let answerY = Self.screenY(answerID, doc, scrollView)
        else {
            Issue.record("Expected the answer")
            return
        }

        // The job's own exit lands after the answer: it settles the row in place.
        reducer.apply(.toolSummary(
            callID: "", parentCallID: "", name: "shell", detail: "building app → j13 · exit 0", command: "make build",
            failed: false, elapsedSeconds: 4.2, error: "", result: "compiling a\ncompiling b\n[j13 · exit 0 · 4s]",
            isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()
        if let after = Self.screenY(answerID, doc, scrollView) {
            #expect(after >= answerY - 0.5)
        }
    }
}
