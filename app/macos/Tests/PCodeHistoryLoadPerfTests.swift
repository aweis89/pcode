import AppKit
import Foundation
import Testing
@testable import Ghostty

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
        doc.minimumLiveCardSeconds = 0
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
}
