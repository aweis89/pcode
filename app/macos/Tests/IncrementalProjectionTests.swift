import AppKit
import Foundation
import Testing
@testable import Pcode

/// `IncrementalProjector` must give exactly what a full projection gives, after every
/// streamed change, whatever the presentation settings do in between.
@MainActor
struct IncrementalProjectionTests {
    /// Deterministic SplitMix64, so a failure replays.
    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(max(1, n))) }
        mutating func oneIn(_ n: Int) -> Bool { int(n) == 0 }
    }

    // MARK: Rows

    static func prompt(_ id: String) -> TranscriptItem {
        TranscriptItem(id: id, payload: .prompt(label: "", text: "do \(id)", isSide: false), spacingAfter: 12)
    }

    static func jobNotice(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prompt(label: "", text: "[j1] make → exit 0 after 3s", isSide: false),
            spacingAfter: 12, isMainTurnPrompt: false, promptSource: "job")
    }

    static func prose(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prose(markdown: "Text \(id)", referenceDefinitions: "", copyMarkdown: nil))
    }

    static func thinking(_ id: String) -> TranscriptItem {
        TranscriptItem(id: id, payload: .thinking(ThinkingPayload(text: "hmm \(id)")))
    }

    static func title(_ id: String) -> TranscriptItem {
        TranscriptItem(id: id, payload: .thinking(ThinkingPayload(text: "**Step \(id)**")), spacingAfter: 0)
    }

    static func tool(
        _ id: String, number: Int, name: String, running: Bool, depth: Int = 0,
        background: Bool = false, failed: Bool = false, detail: String? = nil,
        workerPrompt: WorkerPrompt? = nil
    ) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: .tool(PeekToolCall(
                id: number, name: name, detail: detail ?? "\(name) \(id)", failed: failed,
                elapsedSeconds: running ? nil : 1.5, command: background ? "make \(id)" : "",
                isRunning: running, isBackgroundJob: background, jobID: background ? "j\(number)" : nil,
                workerPrompt: workerPrompt), isExpanded: false),
            spacingAfter: 5, depth: depth)
    }

    static func settled(_ item: TranscriptItem, workerPrompt: WorkerPrompt? = nil) -> TranscriptItem {
        guard case .tool(let call, let expanded) = item.payload else { return item }
        return TranscriptItem(
            id: item.id,
            payload: .tool(PeekToolCall(
                id: call.id, name: call.name, detail: call.detail, failed: call.failed,
                elapsedSeconds: 2, command: call.command, output: "done", isRunning: false,
                isBackgroundJob: call.isBackgroundJob, jobID: call.jobID,
                workerPrompt: workerPrompt ?? call.workerPrompt), isExpanded: expanded),
            spacingAfter: item.spacingAfter, revision: item.revision &+ 1, depth: item.depth)
    }

    // MARK: Randomized streaming

    /// A conversation streaming row by row, with settles, edits to old rows and setting
    /// changes, projected incrementally and in full after every step.
    private func replay(seed: UInt64, steps: Int) async -> (incremental: Int, total: Int) {
        var rng = Rng(state: seed)
        var projector = IncrementalProjector()
        var rows: [TranscriptItem] = []
        var inputs = ProjectionInputs(groupTools: true, demoteNotes: true)
        // Half the runs fold sections and finished work instead of dimming notes.
        let folds = seed.isMultiple(of: 2)
        if folds {
            inputs.demoteNotes = false
            inputs.foldFinishedWork = true
            inputs.foldSections = true
        }
        var unchanged = 0
        var counter = 0
        var running: [String] = []
        var message = "m0"
        var block = 0
        var lastFull = ToolGrouper.Projection(items: [], groupIDByRawItemID: [:])
        var incremental = 0
        let names = ["read_file", "grep", "edit_file", "shell", "list_files", "write_file"]

        func index(of id: String) -> Int? { rows.firstIndex { $0.id == id } }
        func append(_ row: TranscriptItem) {
            unchanged = min(unchanged, rows.count)
            rows.append(row)
        }
        func replace(at i: Int, with row: TranscriptItem) {
            unchanged = min(unchanged, i)
            rows[i] = row
        }
        func newMessage() {
            counter += 1
            message = "m\(counter)"
            block = 0
        }

        newMessage()
        append(Self.prompt("p0"))
        for step in 0..<steps {
            counter += 1
            let roll = rng.int(100)
            switch roll {
            case 0..<6:
                append(Self.prompt("p\(counter)"))
                newMessage()
            case 6..<22:
                if rng.oneIn(3) { newMessage() }
                block += 1
                append(Self.prose("\(message)-b\(block)"))
            case 22..<27:
                append(rng.oneIn(3) ? Self.thinking("t\(counter)") : Self.title("t\(counter)"))
                newMessage()
            case 27..<45:
                let id = "call-\(counter)"
                append(Self.tool(id, number: counter, name: names[rng.int(names.count)], running: true))
                running.append(id)
                newMessage()
            case 45..<50:
                let id = "call-\(counter)"
                append(Self.tool(id, number: counter, name: "shell", running: true, background: true))
                running.append(id)
            case 50..<55:
                let id = "call-\(counter)"
                append(Self.tool(id, number: counter, name: "delegate_task", running: true,
                                 detail: "worker · task \(counter)"))
                running.append(id)
                for child in 0..<rng.int(4) {
                    let childID = "call-\(counter)-c\(child)"
                    append(Self.tool(childID, number: counter * 10 + child, name: names[rng.int(names.count)],
                                     running: rng.oneIn(2), depth: 1))
                }
            case 55..<57:
                append(Self.jobNotice("job-\(counter)"))
                if folds, rng.oneIn(2) {
                    // A message left unanswered, then a turn a finished job started.
                    append(TranscriptItem(
                        id: "steer-\(counter)", payload: .prompt(label: "", text: "why?", isSide: false),
                        spacingAfter: 12, isMainTurnPrompt: false))
                    append(TranscriptItem(
                        id: "wake-\(counter)",
                        payload: .prompt(label: "", text: "[j1] make → exit 0 after 3s", isSide: false),
                        spacingAfter: 12, isMainTurnPrompt: true, promptSource: "job"))
                    newMessage()
                }
            case 57..<75:
                guard !running.isEmpty else { continue }
                let id = running.remove(at: rng.int(running.count))
                guard let i = index(of: id) else { continue }
                var prompt: WorkerPrompt?
                if case .tool(let call, _) = rows[i].payload, call.isDelegate, rng.oneIn(2) {
                    prompt = WorkerPrompt.report(
                        name: call.name, result: "---\nworker_id: w\(counter)\n---\n\nreport \(counter)")
                    // Sometimes a delayed report anchors further down the conversation.
                    if rng.oneIn(2), let anchor = rows.last?.id { prompt?.afterItemID = anchor }
                }
                replace(at: i, with: Self.settled(rows[i], workerPrompt: prompt))
            case 75..<78:
                // An edit to some older row (a late expansion or spacing fix).
                guard !rows.isEmpty else { continue }
                let i = rng.int(rows.count)
                replace(at: i, with: rows[i].withSpacingAfter(rows[i].spacingAfter + 1))
            case 78..<81:
                // A failed delegation retried successfully.
                append(Self.tool("call-\(counter)-a", number: counter, name: "delegate_task", running: false,
                                 failed: true, detail: "worker · task \(counter) → Retry requested"))
                append(Self.tool("call-\(counter)-b", number: counter + 1, name: "delegate_task", running: false,
                                 detail: "worker · task \(counter) → Completed"))
            case 81..<84:
                switch rng.int(4) {
                case 0: inputs.groupTools.toggle()
                case 1: inputs.hideThinking.toggle()
                case 2: if folds { inputs.foldSections.toggle() } else { inputs.demoteNotes.toggle() }
                default:
                    inputs.expansion.automatic = inputs.expansion.automatic.isEmpty ? [.reads, .edits] : []
                }
            case 84..<92:
                // Open or shut something the last projection showed.
                let groups = lastFull.items.filter { $0.kind == .toolGroup || $0.kind == .narration || $0.kind == .thinking }
                guard !groups.isEmpty else { continue }
                let id = groups[rng.int(groups.count)].id
                switch rng.int(4) {
                case 0: inputs.expandedGroupIDs.formSymmetricDifference([id])
                case 1: inputs.expansion.collapsed.formSymmetricDifference([id])
                case 2: inputs.expandedNoteIDs.formSymmetricDifference([id])
                default: inputs.absorbPulses[id, default: 0] &+= 1
                }
            case 92..<96:
                guard !rows.isEmpty else { continue }
                let id = rows[rng.int(rows.count)].id
                inputs.heldOpenIDs.formSymmetricDifference([id])
                if folds {
                    let section = WorkSection.id(forFirstRowID: id)
                    if rng.oneIn(2) { inputs.heldSectionIDs.formSymmetricDifference([section]) }
                    inputs.closedSectionIDs = rng.oneIn(2) ? [section] : []
                }
            default:
                let events = lastFull.items.filter { $0.id.hasPrefix("events-") }
                if let row = events.first { inputs.openEventIDs.formSymmetricDifference([row.id]) }
            }

            let result = projector.project(rows: rows, unchangedPrefixCount: unchanged, inputs: inputs)
            let full = inputs.project(rows)
            if let difference = IncrementalProjector.difference(result, full) {
                Issue.record("seed \(seed) step \(step): \(difference)")
                return (incremental, step)
            }
            if projector.lastPath == .incremental { incremental += 1 }
            lastFull = full
            unchanged = rows.count
            // This suite shares the main actor with real UI timers and continuations.
            // Don't monopolize it for the entire 16,000-step equivalence check.
            await Task.yield()
        }
        return (incremental, steps)
    }

    @Test func incrementalMatchesFullProjectionAcrossRandomStreams() async {
        var incremental = 0
        var total = 0
        for seed in UInt64(1)...40 {
            let run = await replay(seed: seed, steps: 400)
            incremental += run.incremental
            total += run.total
        }
        // The point of it: most projections skip the history.
        #expect(incremental * 2 > total, "only \(incremental) of \(total) projections were incremental")
    }

    @Test func tailOnlyChangeProjectsOnlyTheLiveTurn() {
        var rows: [TranscriptItem] = []
        for turn in 0..<50 {
            rows.append(Self.prompt("p\(turn)"))
            for call in 0..<6 {
                rows.append(Self.tool("call-\(turn)-\(call)", number: turn * 10 + call, name: "read_file", running: false))
            }
            rows.append(Self.prose("turn-\(turn)-md-0-0"))
        }
        rows.append(Self.prompt("live"))
        rows.append(Self.tool("call-live", number: 9999, name: "shell", running: true))
        let inputs = ProjectionInputs(groupTools: true, demoteNotes: true)
        var projector = IncrementalProjector()
        _ = projector.project(rows: rows, unchangedPrefixCount: 0, inputs: inputs)

        let last = rows.count - 1
        rows[last] = Self.settled(rows[last])
        let result = projector.project(rows: rows, unchangedPrefixCount: last, inputs: inputs)
        #expect(projector.lastPath == .incremental)
        #expect(projector.lastProjectedRowCount == 2)
        let historyCount = result.items.prefix { $0.id != "live" }.count
        #expect(projector.reusedItemCount == historyCount)
        #expect(IncrementalProjector.difference(result, inputs.project(rows)) == nil)

        // Advancing the wall reprojects the previous live turn. Even though it's now
        // cached, only the already frozen display rows can skip comparison this time.
        rows[last] = rows[last].withSpacingAfter(17)
        rows.append(Self.prompt("next"))
        let advanced = projector.project(rows: rows, unchangedPrefixCount: last, inputs: inputs)
        #expect(projector.reusedItemCount == historyCount)
        #expect(IncrementalProjector.difference(advanced, inputs.project(rows)) == nil)
        _ = projector.project(rows: rows, unchangedPrefixCount: rows.count, inputs: inputs)
        #expect(projector.reusedItemCount == advanced.items.count - 1)

        // An edit above the live turn starts over from the top.
        rows[3] = rows[3].withSpacingAfter(9)
        _ = projector.project(rows: rows, unchangedPrefixCount: 3, inputs: inputs)
        #expect(projector.lastPath == .full)
        #expect(projector.reusedItemCount == 0)
    }

    @Test func workerReportAnchoredPastTheWallFallsBack() throws {
        var rows: [TranscriptItem] = [Self.prompt("p0")]
        let delegate = Self.tool("call-d", number: 1, name: "delegate_task", running: true, detail: "worker · job")
        rows.append(delegate)
        rows.append(Self.prompt("p1"))
        rows.append(Self.prose("m1-b0"))
        let inputs = ProjectionInputs(groupTools: true, demoteNotes: true)
        var projector = IncrementalProjector()
        _ = projector.project(rows: rows, unchangedPrefixCount: 0, inputs: inputs)

        var report = try #require(WorkerPrompt.report(
            name: "delegate_task", result: "---\nworker_id: w1\n---\n\nall done"))
        report.afterItemID = "m1-b0"
        rows[1] = Self.settled(delegate, workerPrompt: report)
        let result = projector.project(rows: rows, unchangedPrefixCount: 1, inputs: inputs)
        #expect(IncrementalProjector.difference(result, inputs.project(rows)) == nil)
        // Later rows in that turn still match, though the arrival pins the prefix.
        rows.append(Self.tool("call-x", number: 2, name: "read_file", running: false))
        let next = projector.project(rows: rows, unchangedPrefixCount: rows.count - 1, inputs: inputs)
        #expect(IncrementalProjector.difference(next, inputs.project(rows)) == nil)
    }

    @Test func derivedKeysAreTracedToTheirRows() {
        let base: Set<String> = ["call-12", "narration-turn-3-md-0"]
        #expect(IncrementalProjector.mayConcern("tool-group-call-12", baseIDs: base))
        #expect(IncrementalProjector.mayConcern("work-group-digest-call-12", baseIDs: base))
        #expect(IncrementalProjector.mayConcern("narration-turn-3-md-0#2", baseIDs: base))
        #expect(!IncrementalProjector.mayConcern("tool-group-call-99", baseIDs: base))
    }
}
