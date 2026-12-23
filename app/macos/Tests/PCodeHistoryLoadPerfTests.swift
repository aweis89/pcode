import AppKit
import Foundation
import os
import Testing
@testable import Pcode

/// Session-switch hot paths: exit-code inference over large tool outputs, and nested-call
/// inserts while replaying a history.
extension PCodeTranscriptTests {
    /// The whole-output implementation `inferredExitCode` used to have; the edge walk must
    /// pick exactly the same candidate lines.
    private static func referenceEdgeLines(_ output: String) -> (head: [String], tail: [String]) {
        let nonEmptyLines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return (Array(nonEmptyLines.prefix(6)), Array(nonEmptyLines.suffix(6)))
    }

    private static func referenceInferredExitCode(_ output: String?) -> Int? {
        guard let output, !output.isEmpty else { return nil }
        let edges = referenceEdgeLines(output)
        let candidates = edges.head + edges.tail
        let commandExited = try! NSRegularExpression(pattern: #"^Command exited with code (-?\d+)\.?$"#)
        for line in candidates {
            let ns = line as NSString
            if let match = commandExited.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
               let code = Int(ns.substring(with: match.range(at: 1))) {
                return code
            }
        }
        let jobMarker = try! NSRegularExpression(pattern: #"\[j\d+ · exit (-?\d+) · [^\]]*\]"#)
        for line in candidates.reversed() {
            let ns = line as NSString
            if let last = jobMarker.matches(in: line, range: NSRange(location: 0, length: ns.length)).last,
               let code = Int(ns.substring(with: last.range(at: 1))) {
                return code
            }
        }
        return nil
    }

    private static let trickyOutputs: [String?] = {
        var outputs: [String?] = [
            nil, "", "\n", "\n\n\n", "   ", " \t \n \t ", "\r\n", "\r\n\r\n  \r\n",
            "Command exited with code 3.",
            "Command exited with code -1",
            "  Command exited with code 7.  ",
            "Command exited with code 2.\n",
            "\nCommand exited with code 2.",
            "a\nb\nc\nCommand exited with code 4.\r\n",
            "Command exited with code 4.\r\nmore\r\n",
            "x\u{2028}Command exited with code 5.\u{2029}y",
            "x\u{85}Command exited with code 6.\u{85}",
            "x\u{0B}Command exited with code 8.\u{0C}z",
            "x\rCommand exited with code 9.\ry",
            "\u{00A0}Command exited with code 10.\u{3000}",
            "out\n[j3 · exit 1 · 2.1s]",
            "[j3 · exit 1 · 2.1s] [j4 · exit 2 · 1s]\nfoo",
            "[j1 · exit 0 · 1s]\nCommand exited with code 12.",
            "é\u{301}\nCommand exited with code 13.\n👍🏽",
            "Command exited with code 14.\n" + (1...20).map { "line \($0)" }.joined(separator: "\n"),
            (1...20).map { "line \($0)" }.joined(separator: "\n") + "\nCommand exited with code 15.",
        ]
        // The match sits right at, or just past, each window's edge.
        for position in [5, 6, 7, 11, 12, 13] {
            var lines = (0..<20).map { "l\($0)" }
            lines[position] = "Command exited with code \(position)."
            outputs.append(lines.joined(separator: "\n"))
            var tailLines = (0..<20).map { "l\($0)" }
            tailLines[19 - position] = "[j9 · exit \(position) · 1s]"
            outputs.append(tailLines.joined(separator: "\n"))
        }
        // Small outputs where head and tail windows overlap, with blank/whitespace lines mixed in.
        for count in 1...13 {
            let lines = (0..<count).map { $0 == count / 2 ? "Command exited with code \($0)." : ($0 % 3 == 0 ? "  \t" : "row\($0)") }
            outputs.append(lines.joined(separator: "\n"))
            outputs.append(lines.joined(separator: "\r\n") + "\r\n")
            outputs.append("\n\n" + lines.joined(separator: "\u{2028}\n") + "\n \n")
        }
        return outputs
    }()

    @Test func edgeNonEmptyLinesMatchesWholeOutputSplit() {
        for output in Self.trickyOutputs {
            guard let output else { continue }
            let edges = PCodePeekToolCall.edgeNonEmptyLines(of: output, count: 6)
            let reference = Self.referenceEdgeLines(output)
            #expect(edges.head == reference.head, "head mismatch for \(output.debugDescription)")
            #expect(edges.tail == reference.tail, "tail mismatch for \(output.debugDescription)")
        }
    }

    @Test func inferredExitCodeMatchesReferenceImplementation() {
        for output in Self.trickyOutputs {
            #expect(
                PCodePeekToolCall.inferredExitCode(fromOutput: output) == Self.referenceInferredExitCode(output),
                "mismatch for \(output.debugDescription)")
        }
        #expect(PCodePeekToolCall.inferredExitCode(fromOutput: "a\nCommand exited with code 3.") == 3)
        #expect(PCodePeekToolCall.inferredExitCode(fromOutput: "a\n[j2 · exit 1 · 3s]") == 1)
    }

    @Test func inferredExitCodeOnMultiMegabyteOutputOnlyReadsItsEdges() {
        let body = (0..<120_000).map { "some build log line number \($0) with text" }.joined(separator: "\n")
        let output = body + "\nCommand exited with code 2."
        let started = Date()
        let code = PCodePeekToolCall.inferredExitCode(fromOutput: output)
        let elapsed = Date().timeIntervalSince(started)
        let referenceStarted = Date()
        let referenceCode = Self.referenceInferredExitCode(output)
        let referenceElapsed = Date().timeIntervalSince(referenceStarted)
        print(String(
            format: "inferredExitCode on %.1f MB: edge walk %.3f ms, whole split %.3f ms",
            Double(output.utf8.count) / 1_000_000, elapsed * 1000, referenceElapsed * 1000))
        #expect(code == 2)
        #expect(code == referenceCode)
        #expect(elapsed < referenceElapsed)
    }

    // MARK: - Nested inserts during history replay

    private static func nestedHistory(parents: Int, childrenPerParent: Int) -> [PCodeHostEvent] {
        var events: [PCodeHostEvent] = []
        for turn in 0..<parents {
            let parent = "d\(turn)"
            events.append(.turnStarted(prompt: "turn \(turn)", isSide: false, runID: "r\(turn)"))
            events.append(.toolStarted(
                callID: parent, parentCallID: "", name: "delegate_task", detail: "agent \(turn)",
                command: "", purpose: ""))
            // A second sub-agent runs alongside the first, so children interleave across parents.
            let sibling = "e\(turn)"
            events.append(.toolStarted(
                callID: sibling, parentCallID: "", name: "delegate_task", detail: "agent \(turn)b",
                command: "", purpose: ""))
            for child in 0..<childrenPerParent {
                for owner in [parent, sibling] {
                    let callID = "\(owner)-c\(child)"
                    events.append(.toolStarted(
                        callID: callID, parentCallID: owner, name: "read_file", detail: "f\(child).swift",
                        command: "", purpose: ""))
                    events.append(.toolSummary(
                        callID: callID, parentCallID: owner, name: "read_file", detail: "f\(child).swift",
                        command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                        isBackgroundJob: false))
                }
            }
            for owner in [parent, sibling] {
                events.append(.toolSummary(
                    callID: owner, parentCallID: "", name: "delegate_task", detail: "agent",
                    command: "", failed: false, elapsedSeconds: 2, error: "", result: "done",
                    isBackgroundJob: false))
            }
            events.append(.message(markdown: "Answer \(turn)"))
            events.append(.turnEnded(status: .complete))
        }
        return events
    }

    @MainActor
    private static func makeDoc() -> PCodeTranscriptDocumentView {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.groupTools = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        return doc
    }

    @Test @MainActor func historyReplayWithNestedCallsKeepsRawOrderAndIndexMap() {
        let events = Self.nestedHistory(parents: 4, childrenPerParent: 5)

        let batched = Self.makeDoc()
        PCodeTranscriptEventReducer(documentView: batched).loadHistory(events)

        // The same events applied one at a time outside a history reload.
        let perEvent = Self.makeDoc()
        let reducer = PCodeTranscriptEventReducer(documentView: perEvent)
        for event in events {
            reducer.apply(event, reveal: false, isLive: false)
        }

        let batchedIDs = batched.rawItems.map(\.id)
        #expect(batchedIDs == perEvent.rawItems.map(\.id))
        for (idx, id) in batchedIDs.enumerated() {
            #expect(batched.indexOfRawItem(id: id) == idx, "stale index for \(id)")
        }
        for (idx, item) in perEvent.rawItems.enumerated() {
            #expect(perEvent.indexOfRawItem(id: item.id) == idx, "stale index for \(item.id)")
        }

        // Each sub-agent's children sit right under it, in arrival order.
        let callIDs = batchedIDs.filter { $0.hasPrefix("call-") }
        var expected: [String] = []
        for turn in 0..<4 {
            for owner in ["d\(turn)", "e\(turn)"] {
                expected.append("call-\(owner)")
                expected += (0..<5).map { "call-\(owner)-c\($0)" }
            }
        }
        #expect(callIDs == expected)
    }

    @Test @MainActor func historyReplayWithManyNestedCallsTiming() {
        let events = Self.nestedHistory(parents: 60, childrenPerParent: 25)
        let doc = Self.makeDoc()
        let started = Date()
        PCodeTranscriptEventReducer(documentView: doc).loadHistory(events)
        let elapsed = Date().timeIntervalSince(started)
        print(String(
            format: "loadHistory: %d events, %d raw rows in %.1f ms",
            events.count, doc.rawItems.count, elapsed * 1000))
        for (idx, item) in doc.rawItems.enumerated() {
            #expect(doc.indexOfRawItem(id: item.id) == idx)
        }
    }

    /// Every top-level tool start tries to finish streaming prose; with none streaming that
    /// must not flush the batch, or catch-up re-groups the whole transcript per call.
    @Test @MainActor func topLevelCatchUpProjectsOnlyAtBatchEnd() {
        let doc = Self.makeDoc()
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        let count = 500
        let projectionsBefore = doc.projectionCount
        doc.coalescingProjection {
            for index in 0..<count {
                reducer.apply(.toolStarted(
                    callID: "t\(index)", parentCallID: "", name: "read_file", detail: "f.swift",
                    command: "", purpose: ""), reveal: false, isLive: true)
            }
            #expect(doc.rawItems.count == count)
            #expect(doc.items.isEmpty)
        }
        #expect(doc.items.count == count)
        #expect(doc.projectionCount - projectionsBefore == 1)
    }

    /// A connect's catch-up (the unsettled turn, applied live) projects once at the end
    /// under `coalescingProjection`, and must land on the same rows as projecting per call.
    @Test @MainActor func coalescedCatchUpMatchesPerEventProjection() {
        // The last turn stays open, as a catch-up's does: its calls are still running.
        var events = Self.nestedHistory(parents: 3, childrenPerParent: 4)
        events.append(.turnStarted(prompt: "live", isSide: false, runID: "live"))
        events.append(.toolStarted(
            callID: "live-d", parentCallID: "", name: "delegate_task", detail: "agent live",
            command: "", purpose: ""))
        events.append(.toolStarted(
            callID: "live-c", parentCallID: "live-d", name: "shell", detail: "make test",
            command: "make test", purpose: ""))
        events.append(.textDelta("Working on it"))
        // Ends on an upsert, so the batch's own closing flush is what projects it.
        events.append(.toolStarted(
            callID: "live-c2", parentCallID: "live-d", name: "read_file", detail: "a.swift",
            command: "", purpose: ""))

        let perEvent = Self.makeDoc()
        let perEventReducer = PCodeTranscriptEventReducer(documentView: perEvent)
        for event in events {
            perEventReducer.apply(event, reveal: false, isLive: true)
        }

        let coalesced = Self.makeDoc()
        let coalescedReducer = PCodeTranscriptEventReducer(documentView: coalesced)
        coalesced.coalescingProjection {
            for event in events {
                coalescedReducer.apply(event, reveal: false, isLive: true)
            }
        }

        #expect(coalesced.rawItems.map(\.id) == perEvent.rawItems.map(\.id))
        #expect(coalesced.items.map(\.id) == perEvent.items.map(\.id))
        for (idx, item) in coalesced.items.enumerated() {
            #expect(coalesced.indexOfItem(id: item.id) == idx, "stale index for \(item.id)")
        }

        // Live events after the catch-up apply on current rows.
        let next: PCodeHostEvent = .toolSummary(
            callID: "live-c", parentCallID: "live-d", name: "shell", detail: "make test",
            command: "make test", failed: false, elapsedSeconds: 1, error: "", result: "ok",
            isBackgroundJob: false)
        perEventReducer.apply(next, reveal: false, isLive: true)
        coalescedReducer.apply(next, reveal: false, isLive: true)
        #expect(coalesced.items.map(\.id) == perEvent.items.map(\.id))
    }

    /// Deferring mounts to the end of a catch-up lands on the same rows, heights and scroll
    /// position as mounting after each message, having laid the tail out once.
    @Test @MainActor func deferredCatchUpMountsLandWherePerMessageMountsDo() {
        var events: [PCodeHostEvent] = [.turnStarted(prompt: "live", isSide: false, runID: "live")]
        for index in 0..<40 {
            events.append(.toolStarted(
                callID: "t\(index)", parentCallID: "", name: "read_file", detail: "f\(index).swift",
                command: "", purpose: ""))
            events.append(.message(markdown: "Note \(index)\n\n- one\n- two `code`\n\nMore prose here."))
        }
        events.append(.textDelta("Still going\n\nand on"))
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        func run(deferring: Bool) -> PCodeTranscriptScrollView {
            let scroll = PCodeTranscriptScrollView(typography: .shared, theme: theme)
            scroll.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
            scroll.layoutSubtreeIfNeeded()
            let doc = scroll.transcriptDocumentView
            doc.groupTools = true
            let reducer = PCodeTranscriptEventReducer(documentView: doc)
            doc.coalescingProjection(deferringMounts: deferring) {
                for event in events { reducer.apply(event, reveal: false, isLive: true) }
                if deferring { #expect(doc.mountedRowCount == 0) }
            }
            doc.scrollToBottomAndPin()
            return scroll
        }
        let each = run(deferring: false), once = run(deferring: true)
        let a = each.transcriptDocumentView, b = once.transcriptDocumentView
        #expect(a.items.map(\.id) == b.items.map(\.id))
        #expect(b.mountedRowCount == a.mountedRowCount && b.mountedRowCount > 0)
        // Pinned to the bottom of its own content.
        #expect(abs(once.contentView.bounds.maxY - b.frame.height) < 1)
    }

    /// Projection copies every delegate row; a background call without a job marker has a
    /// nil `jobID`, and the copies must not rescan its output for one each time.
    @Test func toolCallCopiesKeepJobIDWithoutRescanningOutput() {
        let output = String(repeating: "worker report line\n", count: 200_000)
        let call = PCodePeekToolCall(
            id: 1, name: "delegate_task", detail: "agent", failed: false, elapsedSeconds: nil,
            command: "", output: output, isRunning: true, isBackgroundJob: true)
        #expect(call.jobID == nil)
        let started = Date()
        var copy = call
        for _ in 0..<200 {
            copy = copy.withNestedSummary(nil).withStreamsOutput(false).withFrozenClock(elapsedSeconds: 1)
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(copy.jobID == nil)
        #expect(copy.output == output)
        #expect(copy.elapsedSeconds == 1)
        // Rescanning ~3.8 MB 600 times takes seconds; plain copies take microseconds.
        #expect(elapsed < 0.5, "copies took \(elapsed)s")
    }

    // MARK: - Job marker scanning

    private static func referenceLastJobMarker(_ result: String?) -> (id: String, outcome: String)? {
        guard let result, !result.isEmpty else { return nil }
        let regex = try! NSRegularExpression(pattern: #"\[(j\d+) · (running|stopped|exit -?\d+) · [^\]]*\]"#)
        let ns = result as NSString
        guard let last = regex.matches(in: result, range: NSRange(location: 0, length: ns.length)).last else {
            return nil
        }
        return (ns.substring(with: last.range(at: 1)), ns.substring(with: last.range(at: 2)))
    }

    @Test func lastJobMarkerMatchesReferenceImplementation() {
        let cases: [String?] = [
            nil,
            "",
            "[j",
            "[j1 · running · 1s",
            "[j · running · 1s]",
            "[j1 · bogus · 1s]",
            "[j1 · exit · 1s]",
            "[j1 · exit - · 1s]",
            "[j1 · running · 1s]",
            "[j14 · running · pid 99 · 0.1s]",
            "out\n[j6 · exit 0 · 3m01s]",
            "out\n[j6 · exit -15 · 2s]",
            "[j6 · exit 2 · 1s]\n[j7 · running · pid 1 · 1s]",
            "[j7 · running · pid 1 · 1s]\n[j7 · stopped · 2s]",
            "prefix [json] [j2 · exit 0 · 0.5s] trailing [jnot]\n",
            "emoji 👍🏽\n[j42 · exit 127 · 4.2s]\nfooter",
            "[j1 · exit 0 · line1\nline2]",
        ]
        for input in cases {
            let actual = PCodeInspectorCommandsStore.lastJobMarker(in: input)
            let expected = Self.referenceLastJobMarker(input)
            #expect(actual?.id == expected?.id, "id mismatch for \(input.debugDescription)")
            #expect(actual?.outcome == expected?.outcome, "outcome mismatch for \(input.debugDescription)")
        }
    }

    @Test func lastJobMarkerOnMultiMegabyteOutputIsFast() {
        let body = (0..<80_000).map { "some build log line number \($0) with text" }.joined(separator: "\n")
        let output = body + "\n[j9 · running · pid 1234 · 5s]"
        let t0 = CFAbsoluteTimeGetCurrent()
        let actual = PCodeInspectorCommandsStore.lastJobMarker(in: output)
        let fastElapsed = CFAbsoluteTimeGetCurrent() - t0

        let t1 = CFAbsoluteTimeGetCurrent()
        let expected = Self.referenceLastJobMarker(output)
        let refElapsed = CFAbsoluteTimeGetCurrent() - t1

        #expect(actual?.id == "j9")
        #expect(actual?.outcome == "running")
        #expect(actual?.id == expected?.id && actual?.outcome == expected?.outcome)
        #expect(fastElapsed < refElapsed)

        // Many unclosed markers without a trailing `]` must stay linear.
        let unclosed = String(repeating: "[j1 · exit 0 · still open\n", count: 10_000)
        #expect(PCodeInspectorCommandsStore.lastJobMarker(in: unclosed) == nil)
    }

    @Test @MainActor func preparedHistoryFlushesTrailingTextDeltaAndResetsStreamingFlag() {
        let events: [PCodeHostEvent] = [
            .turnStarted(prompt: "Streamed", isSide: false, runID: "r1"),
            .textDelta("Partial "),
            .textDelta("answer"),
        ]
        let prepared = PCodeTranscriptEventReducer.prepareHistory(events, showThinking: true)
        #expect(!prepared.reducerState.streamedTextInCurrentMessage)
        #expect(prepared.rawItems.contains { item in
            if case .prose(let md, _, _, _, _, _) = item.payload { return md.contains("Partial answer") }
            return false
        })

        let doc = Self.makeDoc()
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadPreparedHistory(prepared, showThinking: true)
        reducer.apply(.textDelta("Next line"), reveal: false, isLive: true)
        reducer.apply(.message(markdown: "Next line"), reveal: false, isLive: true)
        #expect(doc.rawItems.contains { $0.id.hasPrefix("host-msg-2") })
    }

    @Test func processArgumentsHandlesLargeArgvBeyond16KiB() throws {
        let largeArg = String(repeating: "x", count: 24_000)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["5", largeArg]
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }
        let argv = PCodeProcess.arguments(proc.processIdentifier)
        #expect(argv.count == 3)
        #expect(argv.last == largeArg)
    }

    // MARK: - Off-main-thread prepared history

    @Test @MainActor func preparedHistoryMatchesLiveLoadHistory() {
        let events: [PCodeHostEvent] = [
            .turnStarted(prompt: "First question", isSide: false, runID: "r1"),
            .thinking(text: "Planning the steps", elapsedSeconds: 0.4),
            .message(markdown: "Checking files first."),
            .toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""),
            .toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false),
            .toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "sub-agent", command: "", purpose: ""),
            .toolStarted(callID: "c1", parentCallID: "d1", name: "grep", detail: "foo", command: "", purpose: ""),
            .toolSummary(callID: "c1", parentCallID: "d1", name: "grep", detail: "foo", command: "", failed: false, elapsedSeconds: 0.2, error: "", result: "hit", isBackgroundJob: false),
            .toolSummary(callID: "d1", parentCallID: "", name: "delegate_task", detail: "sub-agent → Completed", command: "", failed: false, elapsedSeconds: 1.2, error: "", result: "report", isBackgroundJob: false),
            .editCompleted(callID: "e1", parentCallID: "", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n", added: 1, removed: 1, truncated: false),
            .message(markdown: "# Done\n\nHere is a summary:\n\n```swift\nlet x = 1\n```\n\n| Col |\n| --- |\n| Val |\n\nAll set."),
            .turnEnded(status: .complete),
            .turnStarted(prompt: "Second question", isSide: false, runID: "r2"),
            .error("Rate limit"),
            .turnEnded(status: .failed),
            .turnStarted(prompt: "", isSide: false, runID: "r2b", continuation: .retry),
            .message(markdown: "Recovered answer."),
            .turnEnded(status: .complete),
        ]

        let storedDemoteNotes = PCodeTranscriptPreferences.storedDemoteNotes()
        let baselineDoc = Self.makeDoc()
        baselineDoc.demoteNotes = storedDemoteNotes
        baselineDoc.showThinking = true
        PCodeTranscriptEventReducer(documentView: baselineDoc).loadHistory(events, showThinking: true)

        let prepared = PCodeTranscriptEventReducer.prepareHistory(events, showThinking: true)
        let preparedDoc = Self.makeDoc()
        preparedDoc.demoteNotes = storedDemoteNotes
        preparedDoc.showThinking = true
        let liveReducer = PCodeTranscriptEventReducer(documentView: preparedDoc)
        liveReducer.loadPreparedHistory(prepared, showThinking: true)

        #expect(preparedDoc.rawItems.map(\.id) == baselineDoc.rawItems.map(\.id))
        #expect(preparedDoc.items.map(\.id) == baselineDoc.items.map(\.id))
        #expect(preparedDoc.rawItems.map(\.spacingAfter) == baselineDoc.rawItems.map(\.spacingAfter))
        #expect(preparedDoc.items.map(\.spacingAfter) == baselineDoc.items.map(\.spacingAfter))
        #expect(prepared.matchingProjection(groupTools: true, demoteNotes: storedDemoteNotes, showThinking: true) != nil)
        #expect(prepared.matchingProjection(groupTools: true, demoteNotes: !storedDemoteNotes, showThinking: true) == nil)
        #expect(prepared.matchingProjection(groupTools: true, demoteNotes: storedDemoteNotes, showThinking: false) == nil)

        // Swapping prepared history over an already-populated doc never publishes an empty frame.
        var hasItemsChanges: [Bool] = []
        preparedDoc.onHasItemsChange = { hasItemsChanges.append($0) }
        liveReducer.loadPreparedHistory(prepared, showThinking: true)
        #expect(hasItemsChanges.isEmpty)

        // Subsequent live events apply seamlessly on top of the restored reducer state.
        liveReducer.apply(.turnStarted(prompt: "Follow-up", isSide: false, runID: "r3"), reveal: false, isLive: true)
        liveReducer.apply(.message(markdown: "Follow-up answer"), reveal: false, isLive: true)
        liveReducer.apply(.turnEnded(status: .complete), reveal: false, isLive: true)
        #expect(preparedDoc.rawItems.contains { item in
            if case .prompt(_, let text, _) = item.payload { return text == "Follow-up" }
            return false
        })
    }

    /// A connect's catch-up applies to the Inspector stores under `coalescingRebuilds`,
    /// which must publish the same lists as rebuilding after every event.
    @Test @MainActor func coalescedInspectorRebuildsMatchPerEvent() {
        let events: [PCodeHostEvent] = [
            .turnStarted(prompt: "Go", isSide: false, runID: "r1"),
            .toolStarted(callID: "s1", parentCallID: "", name: "shell", detail: "make", command: "make", purpose: ""),
            .toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "sub-agent", command: "", purpose: ""),
            .toolStarted(callID: "c1", parentCallID: "d1", name: "grep", detail: "foo", command: "", purpose: ""),
            .toolSummary(callID: "c1", parentCallID: "d1", name: "grep", detail: "foo", command: "", failed: false, elapsedSeconds: 0.2, error: "", result: "hit", isBackgroundJob: false),
            .toolSummary(callID: "s1", parentCallID: "", name: "shell", detail: "make", command: "make", failed: true, elapsedSeconds: 1, error: "", result: "boom", isBackgroundJob: false),
            .editCompleted(callID: "e1", parentCallID: "", path: "/tmp/project/a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n", added: 1, removed: 1, truncated: false),
            .editCompleted(callID: "e2", parentCallID: "d1", path: "/tmp/project/b.swift", operation: "edit", patch: "@@ -1 +1,2 @@\n-x\n+y\n+z\n", added: 2, removed: 1, truncated: false),
            .toolStarted(callID: "s2", parentCallID: "", name: "shell", detail: "ls", command: "ls", purpose: ""),
        ]
        let start = Date(timeIntervalSince1970: 1_000_000)

        func run(coalesced: Bool) -> (PCodeInspectorCommandsStore, PCodeInspectorAgentsStore, PCodeSessionChangesStore) {
            let commands = PCodeInspectorCommandsStore()
            let agents = PCodeInspectorAgentsStore()
            let changes = PCodeSessionChangesStore(sessionDirectory: "/tmp/project")
            let applyAll = {
                for (offset, event) in events.enumerated() {
                    let now = start.addingTimeInterval(Double(offset))
                    commands.apply(event, now: now)
                    agents.apply(event, now: now)
                    changes.apply(event, now: now)
                }
            }
            if coalesced {
                changes.coalescingRebuilds {
                    agents.coalescingRebuilds {
                        commands.coalescingRebuilds {
                            applyAll()
                            // Deferred: nothing is published until the batch ends.
                            #expect(commands.commands.isEmpty)
                            #expect(agents.agents.isEmpty)
                            #expect(changes.sessionFiles.isEmpty)
                        }
                    }
                }
            } else {
                applyAll()
            }
            return (commands, agents, changes)
        }

        let perEvent = run(coalesced: false)
        let batched = run(coalesced: true)
        #expect(!perEvent.0.commands.isEmpty)
        #expect(batched.0.commands == perEvent.0.commands)
        #expect(!perEvent.1.agents.isEmpty)
        #expect(batched.1.agents.map(\.id) == perEvent.1.agents.map(\.id))
        #expect(batched.1.agents.map(\.status) == perEvent.1.agents.map(\.status))
        #expect(perEvent.2.sessionFiles.count == 2)
        #expect(batched.2.sessionFiles.map(\.path) == perEvent.2.sessionFiles.map(\.path))
        #expect(batched.2.sessionStats.added == perEvent.2.sessionStats.added)
    }

    // MARK: - Deferred changes-store hunk parsing

    @Test @MainActor func deferredChangesStoreHunkParsingPreservesStatsAndHydratesOnDemand() {
        let parseCalls = OSAllocatedUnfairLock(initialState: 0)
        let store = PCodeSessionChangesStore(
            sessionDirectory: "/tmp/project",
            parseHunks: { patch in
                parseCalls.withLock { $0 += 1 }
                return PCodeDiffParser.parseHunks(patch)
            })
        store.setDefersHunkParsing(true)
        store.apply(.history([
            .editCompleted(
                callID: "c1",
                parentCallID: "",
                path: "/tmp/project/Foo.swift",
                operation: "edit",
                patch: "@@ -1,2 +1,3 @@\n a\n-b\n+c\n+d\n",
                added: 2,
                removed: 1,
                truncated: false),
        ]))

        // Stats and file list are immediately accurate with zero hunk parsing.
        #expect(parseCalls.withLock { $0 } == 0)
        #expect(store.sessionFiles.count == 1)
        #expect(store.sessionStats.added == 2)
        #expect(store.sessionStats.removed == 1)
        #expect(store.sessionFiles[0].hunks.isEmpty)

        // Hydrating one edit via `singleEdit(for:)` backfills its bucket entry so opening
        // the inspector later does not parse the same patch a second time.
        #expect(!(store.singleEdit(for: "c1")?.hunks.isEmpty ?? true))
        #expect(parseCalls.withLock { $0 } == 1)
        store.setDefersHunkParsing(false)
        #expect(parseCalls.withLock { $0 } == 1)
        #expect(!store.sessionFiles[0].hunks.isEmpty)

        // A 0-hunk patch is still only parsed once while deferred.
        store.setDefersHunkParsing(true)
        store.apply(.editCompleted(
            callID: "c2",
            parentCallID: "",
            path: "/tmp/project/Bin.dat",
            operation: "edit",
            patch: "Binary files differ",
            added: 0,
            removed: 0,
            truncated: false))
        #expect(parseCalls.withLock { $0 } == 1)
        #expect(store.singleEdit(for: "c2")?.hunks.isEmpty == true)
        #expect(parseCalls.withLock { $0 } == 2)
        #expect(store.singleEdit(for: "c2")?.hunks.isEmpty == true)
        #expect(parseCalls.withLock { $0 } == 2)
    }

    // MARK: - Direct hostID fast path

    @Test func liveHostTargetDirectHostIDSkipsScanningOtherHosts() throws {
        // Keep path short enough for macOS `sockaddr_un.sun_path` (104 bytes).
        let dir = URL(fileURLWithPath: "/tmp/pcode-ht-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetID = "aaaa1111"
        let otherID = "bbbb2222"
        let pid = Darwin.getpid()
        let targetJSON = #"{"id":"aaaa1111","pid":\#(pid),"session_id":"sess-1","state":"idle","show_thinking":"scrollback"}"#
        let otherJSON = #"{"id":"bbbb2222","pid":\#(pid + 1),"session_id":"sess-2","state":"idle"}"#
        try targetJSON.write(to: dir.appendingPathComponent("\(targetID).json"), atomically: true, encoding: .utf8)
        try otherJSON.write(to: dir.appendingPathComponent("\(otherID).json"), atomically: true, encoding: .utf8)

        // Create a real Unix socket for targetID so lstat sees S_IFSOCK.
        let sockPath = dir.appendingPathComponent("\(targetID).sock").path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { if fd >= 0 { Darwin.close(fd) } }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: 104) { dst in
                for i in 0..<min(bytes.count, 103) { dst[i] = bytes[i] }
                dst[min(bytes.count, 103)] = 0
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)

        var probedPIDs: [Int32] = []
        let found = PCodeSessionInfo.liveHostTarget(
            forSessionID: "sess-1",
            hostID: targetID,
            in: dir,
            isAlive: { p in
                probedPIDs.append(p)
                return p == pid
            })
        #expect(found?.hostID == targetID)
        #expect(found?.socketPath == sockPath)
        #expect(found?.showThinking == "scrollback")
        // Fast path only probed the named host's PID, never the unrelated host.
        #expect(probedPIDs == [pid])
    }

    // MARK: - Bridged __NSCFString history covers() performance

    @Test func historyCoversMultiMegabyteBridgedNonASCIIJSONStringsQuickly() throws {
        // Build ~10 MB of JSON records rich in non-ASCII punctuation and emoji — the exact
        // content that previously forced Swift's `_stringCompareSlow` + NFD/NFC normalization
        // across bridged `__NSCFString` values decoded by `JSONSerialization`.
        let nonASCIIChunk = String(
            repeating: "Summary — step → “café” … check 🚀 result • line\n",
            count: 200)
        var records: [[String: Any]] = []
        records.reserveCapacity(800)
        for turn in 0..<200 {
            let runID = "run-\(turn)"
            records.append([
                "version": 1,
                "kind": "turn_started",
                "prompt": "Investigate switch lag — pass \(turn) → résumé …",
                "run_id": runID,
            ])
            records.append([
                "version": 1,
                "kind": "Thinking",
                "text": "Thinking — turn \(turn) …\n" + nonASCIIChunk,
                "elapsed_seconds": 0.4,
                "run_id": runID,
            ])
            records.append([
                "version": 1,
                "kind": "ToolSummary",
                "call_id": "call-\(turn)",
                "name": "shell",
                "detail": "rg — match → \(turn)",
                "command": "rg 'café'",
                "failed": false,
                "result": nonASCIIChunk,
                "run_id": runID,
            ])
            records.append([
                "version": 1,
                "kind": "Message",
                "markdown": "## Turn \(turn) — Done ✅\n\n" + nonASCIIChunk,
                "run_id": runID,
            ])
        }

        let payload = try JSONSerialization.data(withJSONObject: records)
        #expect(payload.count > 5_000_000, "expected multi-MB JSON payload")

        func decodeFresh() throws -> [PCodeHostEvent] {
            let raw = try #require(JSONSerialization.jsonObject(with: payload) as? [[String: Any]])
            return raw.compactMap { PCodeHostEventDecoder.decodeJournalRecord($0) }
        }

        // Decode twice so both arrays hold independent foreign `__NSCFString` instances.
        let diskHistory = try decodeFresh()
        let welcomeHistory = try decodeFresh()
        #expect(diskHistory.count == records.count)

        let started = CFAbsoluteTimeGetCurrent()
        let matches = PCodeHostEvent.history(diskHistory, covers: welcomeHistory)
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        print(String(
            format: "history(_:covers:) on %.1f MB bridged non-ASCII JSON: %.1f ms",
            Double(payload.count) / 1_000_000, elapsed * 1000))
        #expect(matches)
        #expect(elapsed < 1.0, "bridged non-ASCII covers() regressed: took \(elapsed)s")

        // A single trailing character change in a same-length bridged `__NSCFString` must still
        // be detected as unequal (exercises the full byte-comparison path, not a length mismatch).
        var mutatedRecords = records
        let lastMarkdown = try #require(mutatedRecords[mutatedRecords.count - 1]["markdown"] as? String)
        let sameLengthMarkdown = String(lastMarkdown.dropLast()) + "!"
        #expect(sameLengthMarkdown.utf16.count == lastMarkdown.utf16.count)
        mutatedRecords[mutatedRecords.count - 1]["markdown"] = sameLengthMarkdown
        let mutatedPayload = try JSONSerialization.data(withJSONObject: mutatedRecords)
        let rawMutated = try #require(JSONSerialization.jsonObject(with: mutatedPayload) as? [[String: Any]])
        let sameLengthMutated = rawMutated.compactMap { PCodeHostEventDecoder.decodeJournalRecord($0) }
        #expect(sameLengthMutated.count == diskHistory.count)
        #expect(!PCodeHostEvent.history(diskHistory, covers: sameLengthMutated))

        var mutated = welcomeHistory
        mutated[mutated.count - 1] = .message(markdown: "different tail — changed")
        #expect(!PCodeHostEvent.history(diskHistory, covers: mutated))
    }
}
