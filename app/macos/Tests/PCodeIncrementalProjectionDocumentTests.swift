import AppKit
import Foundation
import Testing
@testable import Pcode

/// The document view's projections, driven by host events, checked against a full
/// projection on every pass (`PCodeIncrementalProjector.verifiesAgainstFullProjection`).
extension PCodeIncrementalProjectionTests {
    private static func makeDocument() -> PCodeTranscriptScrollView {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.showThinking = true
        return scrollView
    }

    /// One turn of realistic events: thinking, narration between tool runs, edits with
    /// previews, a background command, a sub-agent with nested calls, and an answer.
    private static func turn(_ n: Int) -> [PCodeHostEvent] {
        func started(_ id: String, _ name: String, parent: String = "", background: Bool = false) -> PCodeHostEvent {
            .toolStarted(callID: id, parentCallID: parent, name: name, detail: "\(name) \(id)",
                         command: name == "shell" ? "make \(id)" : "", purpose: "",
                         isBackgroundJob: background)
        }
        func done(_ id: String, _ name: String, parent: String = "", background: Bool = false) -> PCodeHostEvent {
            .toolSummary(callID: id, parentCallID: parent, name: name, detail: "\(name) \(id)",
                         command: name == "shell" ? "make \(id)" : "", failed: false, elapsedSeconds: 1,
                         error: "", result: "ok", isBackgroundJob: background)
        }
        var events: [PCodeHostEvent] = [
            .turnStarted(prompt: "turn \(n)", isSide: false, runID: "r\(n)"),
            .thinking(text: "Planning \(n)", elapsedSeconds: 1),
            .textDelta("Looking around first."),
            .message(markdown: "Looking around first."),
        ]
        for call in 0..<4 {
            let id = "c\(n)-r\(call)"
            events += [started(id, call.isMultiple(of: 2) ? "read_file" : "grep"), done(id, "read_file")]
        }
        events += [.textDelta("Now editing."), .message(markdown: "Now editing.")]
        for edit in 0..<3 {
            let id = "c\(n)-e\(edit)"
            events += [
                started(id, "edit_file"),
                .editPreview(callID: id, path: "f\(edit).swift", text: "x", kind: "edit"),
                .editPreview(callID: id, path: "f\(edit).swift", text: "xy", kind: "edit"),
                .editCompleted(callID: id, parentCallID: "", path: "f\(edit).swift", operation: "edit",
                               patch: "@@ -1 +1 @@\n-a\n+b\n", added: 1, removed: 1, truncated: false),
                done(id, "edit_file"),
            ]
        }
        let job = "c\(n)-job"
        events += [started(job, "shell", background: true), .commandOutput(callID: job, command: "make", output: "building")]
        let agent = "c\(n)-agent"
        events.append(.toolStarted(callID: agent, parentCallID: "", name: "delegate_task", detail: "worker · task \(n)",
                                   command: "", purpose: "", agent: "worker", task: "task \(n)"))
        for child in 0..<3 {
            let id = "c\(n)-a\(child)"
            events += [started(id, "read_file", parent: agent), done(id, "read_file", parent: agent)]
        }
        events += [
            done(agent, "delegate_task"),
            done(job, "shell", background: true),
            .thinking(text: "Wrapping up \(n)", elapsedSeconds: 1),
            .textDelta("Answer \(n) is ready."),
            .message(markdown: "Answer \(n) is ready."),
            .turnEnded(status: .complete),
        ]
        return events
    }

    @Test func comparesOnlyTheSeamAndLiveTurnUntilADirectDisplayWrite() {
        let scroll = Self.makeDocument()
        defer { withExtendedLifetime(scroll) {} }
        let doc = scroll.transcriptDocumentView
        let history = (0..<100).flatMap { [Self.prompt("p\($0)"), Self.prose("answer\($0)")] }
        doc.setItems(history + [Self.prompt("live")], pinToBottom: true)
        let historyCount = doc.items.count - 1
        #expect(historyCount == 200)

        func appendProjected(_ id: String) {
            doc.coalescingProjection { _ = doc.upsertItem(Self.thinking(id)) }
        }
        // The first comparison establishes a match. Each append then needs only the
        // last history row plus the live rows, even after a length-changing diff.
        appendProjected("a")
        #expect(doc.lastSkippedDisplayComparisons == 0)
        appendProjected("b")
        #expect(doc.lastSkippedDisplayComparisons == historyCount - 1)
        appendProjected("c")
        #expect(doc.lastSkippedDisplayComparisons == historyCount - 1)

        let before = doc.projectionCount
        _ = doc.upsertItem(Self.prose("direct"))
        #expect(doc.projectionCount == before)
        appendProjected("d")
        #expect(doc.lastProjectionWasIncremental)
        #expect(doc.lastSkippedDisplayComparisons == 0)
        appendProjected("e")
        #expect(doc.lastSkippedDisplayComparisons == historyCount - 1)
        doc.showThinking = false
        #expect(doc.lastSkippedDisplayComparisons == 0)
        #expect(!doc.items.contains { $0.kind == .thinking })
    }

    @Test func documentProjectionsMatchFullProjectionWhileStreaming() {
        let saved = PCodeIncrementalProjector.verifiesAgainstFullProjection
        PCodeIncrementalProjector.verifiesAgainstFullProjection = true
        PCodeIncrementalProjector.mismatches.removeAll()
        defer { PCodeIncrementalProjector.verifiesAgainstFullProjection = saved }

        let scroll = Self.makeDocument()
        let doc = scroll.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory((0..<12).flatMap(Self.turn))

        var incremental = 0
        var projections = 0
        var skipped = 0
        for n in 12..<16 {
            for (index, event) in Self.turn(n).enumerated() {
                let before = doc.projectionCount
                reducer.apply(event, reveal: true, isLive: true)
                if doc.projectionCount != before {
                    projections += 1
                    skipped += doc.lastSkippedDisplayComparisons
                    if doc.lastProjectionWasIncremental { incremental += 1 }
                }
                // Settings flipped mid-stream reproject the whole history.
                if n == 13 && index == 10 { doc.showThinking = false }
                if n == 14 && index == 6 { doc.groupTools = false }
                if n == 14 && index == 20 { doc.groupTools = true }
                if n == 15 && index == 8 { doc.demoteNotes = false }
            }
        }
        #expect(PCodeIncrementalProjector.mismatches.isEmpty, "\(PCodeIncrementalProjector.mismatches.prefix(3))")
        #expect(projections > 20)
        #expect(skipped > 0, "the verified stream never exercised the display shortcut")
        #expect(incremental * 2 > projections, "only \(incremental) of \(projections) projections were incremental")
    }

    /// Opt-in: replay a real session live on top of its own history with verification on.
    ///
    ///     TEST_RUNNER_PCODE_INCREMENTAL_REPLAY=/tmp/bench.jsonl \
    ///         make app-test ONLY='PCodeIncrementalProjectionTests'
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PCODE_INCREMENTAL_REPLAY"] != nil))
    func realSessionMatchesFullProjection() throws {
        let path = try #require(ProcessInfo.processInfo.environment["PCODE_INCREMENTAL_REPLAY"])
        let events = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: path).events
        try #require(!events.isEmpty)
        let saved = PCodeIncrementalProjector.verifiesAgainstFullProjection
        PCodeIncrementalProjector.verifiesAgainstFullProjection = true
        PCodeIncrementalProjector.mismatches.removeAll()
        defer { PCodeIncrementalProjector.verifiesAgainstFullProjection = saved }

        // History up to the last few turns, then those turns streamed live.
        let starts = events.indices.filter { if case .turnStarted = events[$0] { return true } else { return false } }
        let split = starts.count > 6 ? starts[starts.count - 6] : 0
        let scroll = Self.makeDocument()
        let doc = scroll.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Array(events[..<split]))
        var incremental = 0
        var projections = 0
        for event in events[split...] {
            let before = doc.projectionCount
            reducer.apply(event, reveal: true, isLive: true)
            if doc.projectionCount != before {
                projections += 1
                if doc.lastProjectionWasIncremental { incremental += 1 }
            }
        }
        let report = "events \(events.count - split) live, projections \(projections), incremental \(incremental), "
            + "mismatches \(PCodeIncrementalProjector.mismatches.count)\n"
            + PCodeIncrementalProjector.mismatches.prefix(5).joined(separator: "\n")
        try? report.write(toFile: "/tmp/pcode-incremental-replay.txt", atomically: true, encoding: .utf8)
        #expect(PCodeIncrementalProjector.mismatches.isEmpty, "\(PCodeIncrementalProjector.mismatches.prefix(3))")
    }
}
