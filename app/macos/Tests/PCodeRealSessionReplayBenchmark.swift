import AppKit
import Foundation
import Testing
@testable import Ghostty

/// Opt-in benchmark: replay a real session's `transcript.jsonl` through every main-thread
/// path a large session takes, and write the timings to a report. Outside the normal
/// app-test list. Run with:
///
///     cp ~/.local/state/pcode/sessions/<id>/transcript.jsonl /tmp/bench.jsonl
///     TEST_RUNNER_PCODE_REPLAY_BENCH=/tmp/bench.jsonl \
///         make app-test ONLY='PCodeRealSessionReplayBenchmark'
///
/// The report goes to `PCODE_REPLAY_BENCH_OUT` (default `/tmp/pcode-replay-bench.txt`),
/// since xcodebuild keeps no console log for Swift Testing.
@MainActor
final class PCodeRealSessionReplayBenchmark {
    private var report: [String] = []

    private func time<T>(_ label: String, _ body: () -> T) -> T {
        let start = CACurrentMediaTime()
        let result = body()
        report.append(String(format: "%-46@ %8.1f ms", label as NSString, (CACurrentMediaTime() - start) * 1000))
        return result
    }

    private static func makeScrollView() -> PCodeTranscriptScrollView {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        scrollView.layoutSubtreeIfNeeded()
        scrollView.transcriptDocumentView.groupTools = true
        return scrollView
    }

    /// Index ranges of each turn, from one `turnStarted` to the next.
    private static func turns(_ events: [PCodeHostEvent]) -> [Range<Int>] {
        var starts: [Int] = []
        for (idx, event) in events.enumerated() {
            if case .turnStarted = event { starts.append(idx) }
        }
        return starts.enumerated().map { pos, start in
            start..<(pos + 1 < starts.count ? starts[pos + 1] : events.count)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PCODE_REPLAY_BENCH"] != nil))
    func replayRealSession() throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["PCODE_REPLAY_BENCH"])
        let out = env["PCODE_REPLAY_BENCH_OUT"] ?? "/tmp/pcode-replay-bench.txt"

        let journal = time("parse transcript.jsonl (off-main in app)") {
            PCodeLiveTranscriptController.readSettledInitialJournal(atPath: path)
        }
        let events = journal.events
        try #require(!events.isEmpty, "no settled events in \(path)")
        let turnRanges = Self.turns(events)
        let biggest = turnRanges.max { $0.count < $1.count } ?? 0..<0
        var toolStarts = 0, textRuns = 0, lastWasText = false
        for event in events[biggest] {
            switch event {
            case .toolStarted: toolStarts += 1; lastWasText = false
            case .textDelta, .message:
                if !lastWasText { textRuns += 1 }
                lastWasText = true
            default: lastWasText = false
            }
        }
        report.append("events \(events.count), turns \(turnRanges.count), biggest turn \(biggest.count) events"
            + " (\(toolStarts) tool starts, \(textRuns) prose runs)")

        // Welcome / disk preload: prepared off-main, installed on main.
        let prepared = time("prepareHistory (off-main in app)") {
            PCodeTranscriptEventReducer.prepareHistory(events)
        }
        do {
            let scroll = Self.makeScrollView()
            let reducer = PCodeTranscriptEventReducer(documentView: scroll.transcriptDocumentView)
            time("MAIN loadPreparedHistory (welcome/preload)") { reducer.loadPreparedHistory(prepared) }
            report.append("  rows: raw \(scroll.transcriptDocumentView.rawItems.count), shown \(scroll.transcriptDocumentView.items.count)")
        }

        // A `history` notification after the handshake: replayed synchronously on main.
        do {
            let scroll = Self.makeScrollView()
            let reducer = PCodeTranscriptEventReducer(documentView: scroll.transcriptDocumentView)
            time("MAIN loadHistory (post-handshake .history)") { reducer.loadHistory(events) }
        }

        // Reconnecting mid-turn: everything before the biggest turn is history, the turn
        // itself arrives as catch-up calls applied live.
        let before = Array(events[..<biggest.lowerBound])
        let turn = Array(events[biggest])
        let beforePrepared = PCodeTranscriptEventReducer.prepareHistory(before)
        for coalesced in [true, false] {
            let scroll = Self.makeScrollView()
            let doc = scroll.transcriptDocumentView
            let reducer = PCodeTranscriptEventReducer(documentView: doc)
            reducer.loadPreparedHistory(beforePrepared)
            let projectionsBefore = doc.projectionCount
            let label = coalesced ? "MAIN catch-up biggest turn, coalesced" : "MAIN catch-up biggest turn, per event"
            time(label) {
                let apply = { for event in turn { reducer.apply(event, reveal: false, isLive: true) } }
                if coalesced { doc.coalescingProjection(apply) } else { apply() }
            }
            report.append("  projections: \(doc.projectionCount - projectionsBefore)")
        }

        // Live streaming of the biggest turn on top of history: the steady-state cost per event.
        do {
            let scroll = Self.makeScrollView()
            let doc = scroll.transcriptDocumentView
            let reducer = PCodeTranscriptEventReducer(documentView: doc)
            reducer.loadPreparedHistory(beforePrepared)
            let projectionsBefore = doc.projectionCount
            var worst = 0.0
            let start = CACurrentMediaTime()
            for event in turn {
                let t0 = CACurrentMediaTime()
                reducer.apply(event, reveal: true, isLive: true)
                worst = max(worst, CACurrentMediaTime() - t0)
            }
            let total = CACurrentMediaTime() - start
            report.append(String(
                format: "%-46@ %8.1f ms (worst event %.1f ms, %d projections)",
                "MAIN live stream biggest turn" as NSString, total * 1000, worst * 1000,
                doc.projectionCount - projectionsBefore))
        }

        // Live streaming of the last turn on top of all the history before it: what a long
        // session pays per event, which should track the turn rather than the history.
        if let last = turnRanges.last, last.lowerBound > 0 {
            let scroll = Self.makeScrollView()
            let doc = scroll.transcriptDocumentView
            let reducer = PCodeTranscriptEventReducer(documentView: doc)
            reducer.loadPreparedHistory(PCodeTranscriptEventReducer.prepareHistory(Array(events[..<last.lowerBound])))
            let projectionsBefore = doc.projectionCount
            var worst = 0.0
            var incremental = 0
            let start = CACurrentMediaTime()
            for event in events[last] {
                let before = doc.projectionCount
                let t0 = CACurrentMediaTime()
                reducer.apply(event, reveal: true, isLive: true)
                worst = max(worst, CACurrentMediaTime() - t0)
                if doc.projectionCount != before, doc.lastProjectionWasIncremental { incremental += 1 }
            }
            let total = CACurrentMediaTime() - start
            report.append(String(
                format: "%-46@ %8.1f ms (%d events, worst event %.1f ms, %d projections, %d incremental)",
                "MAIN live stream last turn" as NSString, total * 1000, last.count, worst * 1000,
                doc.projectionCount - projectionsBefore, incremental))
        }

        let text = report.joined(separator: "\n") + "\n"
        try text.write(toFile: out, atomically: true, encoding: .utf8)
    }
}
