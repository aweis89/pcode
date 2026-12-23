import AppKit
import Foundation
import Testing
@testable import Pcode

/// Demoted notes between tool calls, and finished sub-agents folding into their run's pill.
extension PCodeTranscriptTests {
    private static func call(
        _ id: Int,
        _ name: String = "read_file",
        running: Bool = false,
        failed: Bool = false
    ) -> PCodePeekToolCall {
        PCodePeekToolCall(
            id: id, name: name, detail: "f\(id).swift", failed: failed,
            elapsedSeconds: running ? nil : 0.2, command: "", isRunning: running)
    }

    private static func tool(
        _ id: String,
        _ name: String = "read_file",
        depth: Int = 0,
        running: Bool = false,
        failed: Bool = false
    ) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(call(abs(id.hashValue % 10_000), name, running: running, failed: failed), isExpanded: false),
            spacingAfter: 4,
            depth: depth)
    }

    private static func prose(_ id: String, _ markdown: String, copy: String? = nil) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id,
            payload: .prose(markdown: markdown, referenceDefinitions: "", copyMarkdown: copy ?? markdown),
            spacingAfter: 8)
    }

    private static func prompt(_ turn: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(id: "turn-\(turn)-prompt", payload: .prompt(label: "", text: "Do it", isSide: false), spacingAfter: 12)
    }

    private static func project(
        _ raw: [PCodeTranscriptItem],
        groupTools: Bool = true,
        demoteNotes: Bool = true,
        expandedGroupIDs: Set<String> = [],
        expandedNoteIDs: Set<String> = [],
        heldOpenIDs: Set<String> = []
    ) -> PCodeToolGrouper.Projection {
        PCodeToolGrouper.project(
            rawItems: raw,
            groupTools: groupTools,
            expandedGroupIDs: expandedGroupIDs,
            absorbPulses: [:],
            heldOpenIDs: heldOpenIDs,
            demoteNotes: demoteNotes,
            expandedNoteIDs: expandedNoteIDs)
    }

    private static func narration(_ item: PCodeTranscriptItem) -> PCodeNarrationPayload? {
        if case .narration(let payload) = item.payload { return payload }
        return nil
    }

    @Test func noteBeforeToolIsDemotedWhileAnswerAndToollessTurnsStayUntouched() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Going to check how **grouping** works:"),
            Self.tool("t1"),
            Self.prose("turn-1-md-b-0", "Here is the answer."),
            Self.prompt("2"),
            Self.prose("turn-2-md-c-0", "No tools in this turn."),
        ]
        let projected = Self.project(raw, groupTools: false)
        #expect(projected.items.map(\.id) == [
            "turn-1-prompt", "narration-turn-1-md-a", "call-t1", "turn-1-md-b-0", "turn-2-prompt", "turn-2-md-c-0",
        ])
        let note = Self.narration(projected.items[1])
        #expect(note?.excerpt == "Going to check how **grouping** works:")
        #expect(note?.markdown == "Going to check how **grouping** works:")
        #expect(note?.hasMore == false)
        #expect(note?.isExpanded == false)
        #expect(projected.narrationIDByRawItemID == ["turn-1-md-a-0": "narration-turn-1-md-a"])
        // The answer and the tool-free turn are the very same rows.
        #expect(projected.items[3].kind == .prose)
        #expect(projected.items[5].kind == .prose)

        // With tool grouping on too, the demoted note and settled tool fold into one work group.
        let grouped = Self.project(raw)
        #expect(grouped.items.map(\.kind) == [.prompt, .toolGroup, .prose, .prompt, .prose])
        #expect(grouped.items[1].id == "work-group-narration-turn-1-md-a")
        if case .toolGroup(let work) = grouped.items[1].payload {
            #expect(work.isWorkGroup)
            #expect(work.noteCount == 1)
            #expect(work.plainSummaryText == "1 read · 1 note")
        } else {
            Issue.record("Expected work-group payload")
        }

        // Expanding the work group mounts the demoted note and settled tool at depth 1.
        let groupedExpanded = Self.project(raw, expandedGroupIDs: ["work-group-narration-turn-1-md-a"])
        #expect(groupedExpanded.items.map(\.kind) == [
            .prompt, .toolGroup, .narration, .tool, .prose, .prompt, .prose,
        ])
        #expect(groupedExpanded.items[2].depth == 1)
        #expect(groupedExpanded.items[3].depth == 1)
    }

    @Test func multiRowNoteCollapsesToOneRowAndExpandsBackInOrder() {
        let full = "Plan:\n\n```swift\nlet x = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |"
        let table = PCodeMarkdownTable(
            headers: [PCodeMarkdownTableCell(markdown: "a", plainText: "a"), PCodeMarkdownTableCell(markdown: "b", plainText: "b")],
            alignments: [.left, .left],
            rows: [])
        let rows: [PCodeTranscriptItem] = [
            Self.prose("turn-1-md-a-0", "Plan:", copy: full),
            PCodeTranscriptItem(
                id: "turn-1-md-a-1",
                payload: .codeBlock(language: "swift", code: "let x = 1", fullCopyCode: "let x = 1", showHeader: true, groupID: nil),
                spacingAfter: 10),
            PCodeTranscriptItem(id: "turn-1-md-a-2", payload: .table(table), spacingAfter: 10),
        ]
        let raw = [Self.prompt("1")] + rows + [Self.tool("t1"), Self.prose("turn-1-md-b-0", "Done.")]

        let collapsed = Self.project(raw, groupTools: false)
        #expect(collapsed.items.map(\.kind) == [.prompt, .narration, .tool, .prose])
        let note = Self.narration(collapsed.items[1])
        #expect(note?.excerpt == "Plan:")
        #expect(note?.markdown == full)
        #expect(note?.hasMore == true)
        #expect(Set(collapsed.narrationIDByRawItemID.keys) == Set(rows.map(\.id)))

        let expanded = Self.project(raw, groupTools: false, expandedNoteIDs: ["narration-turn-1-md-a"])
        #expect(expanded.items.map(\.id) == [
            "turn-1-prompt", "narration-turn-1-md-a", "turn-1-md-a-0", "turn-1-md-a-1", "turn-1-md-a-2", "call-t1", "turn-1-md-b-0",
        ])
        #expect(Self.narration(expanded.items[1])?.isExpanded == true)
        #expect(expanded.items[2...4].map(\.kind) == [.prose, .codeBlock, .table])

        // With tool grouping on, level-1 expands to the note + tool and level-2 note expansion
        // keeps the expanded rows inside the same work group without splitting it.
        let grouped = Self.project(raw)
        #expect(grouped.items.map(\.kind) == [.prompt, .toolGroup, .prose])
        let level1 = Self.project(raw, expandedGroupIDs: ["work-group-narration-turn-1-md-a"])
        #expect(level1.items.map(\.kind) == [.prompt, .toolGroup, .narration, .tool, .prose])
        let level2 = Self.project(
            raw,
            expandedGroupIDs: ["work-group-narration-turn-1-md-a"],
            expandedNoteIDs: ["narration-turn-1-md-a"])
        #expect(level2.items.map(\.id) == [
            "turn-1-prompt", "work-group-narration-turn-1-md-a", "narration-turn-1-md-a",
            "turn-1-md-a-0", "turn-1-md-a-1", "turn-1-md-a-2", "call-t1", "turn-1-md-b-0",
        ])
        #expect(level2.items[2...6].allSatisfy { $0.depth == 1 })

        // A message opening with code or a table shows a one-line stand-in.
        let codeFirst = Self.project([Self.prompt("2"), rows[1], Self.tool("t2"), Self.prose("turn-2-md-z-0", "ok")], groupTools: false)
        #expect(Self.narration(codeFirst.items[1])?.excerpt == "swift: `let x = 1`")
        let tableFirst = Self.project([Self.prompt("3"), rows[2], Self.tool("t3"), Self.prose("turn-3-md-z-0", "ok")], groupTools: false)
        #expect(Self.narration(tableFirst.items[1])?.excerpt == "a · b")
    }

    @Test func notesPreferenceOffLeavesProjectionAsBefore() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Checking:"),
            Self.tool("t1"),
            Self.tool("t2"),
            Self.prose("turn-1-md-b-0", "Reading more:"),
            Self.tool("t3"),
            Self.prose("turn-1-md-c-0", "Answer."),
        ]
        for groupTools in [false, true] {
            let before = PCodeToolGrouper.project(
                rawItems: raw, groupTools: groupTools, expandedGroupIDs: [], absorbPulses: [:])
            let off = Self.project(raw, groupTools: groupTools, demoteNotes: false, expandedNoteIDs: ["narration-turn-1-md-a"])
            #expect(off.items.map(\.id) == before.items.map(\.id))
            #expect(off.items.map(\.kind) == before.items.map(\.kind))
            #expect(off.items.map(\.spacingAfter) == before.items.map(\.spacingAfter))
            #expect(off.narrationIDByRawItemID.isEmpty)
            #expect(!off.items.contains { $0.kind == .narration })
        }
        #expect(PCodeToolGrouper.project(rawItems: raw, groupTools: false, expandedGroupIDs: [], absorbPulses: [:]).items.map(\.id) == raw.map(\.id))
    }

    @Test func transcriptPreferencesDefaultsToFullSizeNotesAndPersistsOptIn() {
        let suite = "PCodeQuietTranscriptTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            Issue.record("Could not create a UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = PCodeTranscriptPreferences(defaults: defaults)
        #expect(prefs.demoteNotes == false)
        prefs.demoteNotes = true
        #expect(PCodeTranscriptPreferences(defaults: defaults).demoteNotes == true)
        prefs.demoteNotes = false
        #expect(PCodeTranscriptPreferences(defaults: defaults).demoteNotes == false)
    }

    @Test @MainActor func noteTurnsIntermediaryLiveAndKeepsExpandStateAcrossUpdates() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        let longNote = Array(repeating: "Going to check how the grouping projection folds runs.", count: 6).joined(separator: " ")
        reducer.apply(.turnStarted(prompt: "Look around", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: longNote + "\n\n```swift\nlet a = 1\n```"), reveal: false)
        // Nothing tool-like after it yet: it may be the answer, so it renders in full.
        #expect(!doc.items.contains { $0.kind == .narration })
        let messageRowIDs = doc.items.filter { $0.kind == .prose || $0.kind == .codeBlock }.map(\.id)
        #expect(messageRowIDs.count == 2)

        // A sub-agent call starting (not groupable, used to take the direct path) demotes it.
        reducer.apply(.toolStarted(callID: "d0", parentCallID: "", name: "delegate_task", detail: "scan", command: "", purpose: ""), reveal: false)
        guard let noteIndex = doc.items.firstIndex(where: { $0.kind == .narration }) else {
            Issue.record("Expected the message to collapse once a tool row followed it")
            return
        }
        let noteID = doc.items[noteIndex].id
        #expect(!doc.items.contains { messageRowIDs.contains($0.id) })

        // The collapsed row clamps to two lines and offers to expand; copy gives the whole message.
        let view = PCodeNarrationRowView()
        guard let note = Self.narration(doc.items[noteIndex]) else { return }
        let attr = PCodeNarrationRowView.attributedText(for: note, typography: PCodeTypography.shared.snapshot, theme: theme)
        let height = view.configure(
            payload: note, attributedText: attr, width: 360,
            typography: PCodeTypography.shared.snapshot, theme: theme, selectedRange: nil, onToggle: {})
        #expect(view.isClamped)
        #expect(view.isExpandable)
        let lineHeight = PCodeTypography.shared.snapshot.lineHeight(scale: PCodeNarrationRowView.bodyScale)
        #expect(height <= lineHeight * 2 + PCodeNarrationRowView.verticalPadding * 2 + 2)
        #expect(note.markdown.contains("let a = 1"))
        #expect(doc.plainTextForCopy(at: noteIndex).hasPrefix("Going to check"))
        // Selecting the whole collapsed row copies the whole message as plain text (no fences).
        doc.selectAll(nil)
        let copied = doc.selectedPlainText()
        #expect(copied.contains("let a = 1"))
        #expect(!copied.contains("```swift"))

        doc.toggleExpansionForAccessibility(id: noteID)
        #expect(doc.items.map(\.id).filter { messageRowIDs.contains($0) } == messageRowIDs)
        #expect(doc.items.first { $0.id == noteID }.flatMap(Self.narration)?.isExpanded == true)

        // Live updates to the same turn keep it expanded.
        reducer.apply(.toolSummary(callID: "d0", parentCallID: "", name: "delegate_task", detail: "scan", command: "", failed: false, elapsedSeconds: 1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "All done."), reveal: false)
        #expect(doc.items.map(\.id).filter { messageRowIDs.contains($0) } == messageRowIDs)
        #expect(doc.items.first { $0.id == noteID }.flatMap(Self.narration)?.isExpanded == true)
        // The final message is the answer and shows in full.
        #expect(doc.items.last?.kind == .prose)
        #expect(doc.items.last.map { $0.plainText } == "All done.")

        doc.toggleExpansionForAccessibility(id: noteID)
        #expect(!doc.items.contains { messageRowIDs.contains($0.id) })

        // Turning the preference off brings every row back.
        doc.demoteNotes = false
        #expect(!doc.items.contains { $0.kind == .narration })
        #expect(doc.items.map(\.id).filter { messageRowIDs.contains($0) } == messageRowIDs)
    }

    @Test @MainActor func subAgentStaysOwnSingleLineWithInlineSummaryAndClickToExpand() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.tool("t1"),
            Self.tool("t0"),
            Self.tool("d1", "delegate_task"),
            Self.tool("c1", depth: 1),
            Self.tool("c2", "shell", depth: 1, failed: true),
            Self.tool("t2"),
            Self.tool("t3"),
        ]
        // Sub-agents never merge into surrounding tool pills and never mount a separate
        // nested group row when collapsed.
        let collapsed = Self.project(raw, demoteNotes: false)
        #expect(collapsed.items.map(\.id) == [
            "turn-1-prompt", "tool-group-call-t1", "call-d1", "tool-group-call-t2",
        ])
        guard case .tool(let dCall, let dExpanded) = collapsed.items[2].payload else {
            Issue.record("Expected delegate tool item")
            return
        }
        #expect(!dExpanded)
        #expect(dCall.canExpand)
        #expect(dCall.nestedSummary == PCodeDelegateNestedSummary(totalCount: 2, failedCount: 1, runningCount: 0, activeTicker: nil))
        #expect(PCodeToolCardView.glyphStatus(for: dCall) == .succeeded)
        let settledAttr = PCodeToolCardView.attributedText(for: dCall, isExpanded: false, typography: snap, theme: theme)
        #expect(settledAttr.string.hasPrefix(dCall.detail))
        #expect(settledAttr.string.contains("2 tools"))
        #expect(settledAttr.string.contains("1 failed"))
        #expect(!settledAttr.string.contains("\n"))
        // Nested calls map back to their parent sub-agent for reveal/anchoring.
        #expect(collapsed.groupIDByRawItemID["call-c1"] == "call-d1")
        #expect(collapsed.groupIDByRawItemID["call-c2"] == "call-d1")

        // Partial-failure groups get the muted attention mark, not the failure cross.
        let mixedPayload = PCodeToolGroupPayload(
            entries: [
                PCodeToolGroupEntry(id: "a", content: .tool(Self.call(1, "edit_file")), depth: 0),
                PCodeToolGroupEntry(id: "b", content: .tool(Self.call(2, "shell", failed: true)), depth: 0),
            ],
            isExpanded: false)
        #expect(PCodeToolGroupCardView.glyphStatus(for: mixedPayload) == .attention)

        // Clicking/expanding the sub-agent mounts its nested calls directly underneath at depth 1.
        let doc = PCodeTranscriptDocumentView(typography: snap, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.setItems(raw, pinToBottom: false)
        #expect(doc.items.map(\.id) == ["turn-1-prompt", "tool-group-call-t1", "call-d1", "tool-group-call-t2"])
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.items.map(\.id) == [
            "turn-1-prompt", "tool-group-call-t1", "call-d1", "call-c1", "call-c2", "tool-group-call-t2",
        ])
        #expect(doc.items[3].depth == 1)
        #expect(doc.items[4].depth == 1)

        // Collapsing folds them back; revealing a nested call re-expands the sub-agent.
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.items.map(\.id) == ["turn-1-prompt", "tool-group-call-t1", "call-d1", "tool-group-call-t2"])
        #expect(doc.revealItem(callID: "c2"))
        #expect(doc.indexOfItem(id: "call-c2") != nil)
    }

    @Test func sameModelActivityShowsOneName() {
        let model = "openai-codex:gpt-6.3-astra"
        let worker = PCodeWorkerActivity(identity: .init(model: model, lead: model), purpose: "Editing tests")
        #expect(PCodeWorkerActivity.label([worker], lead: "") == "Codex: Astra 6.3 · Editing tests")
        #expect(PCodeWorkerActivity.label([worker, worker], lead: "") == "Codex: Astra 6.3 · 2 workers active")
        // The same model from another provider is a different route, so both are named.
        let api = PCodeWorkerActivity(
            identity: .init(model: "openai@work:gpt-6.3-astra", lead: model), purpose: "Editing tests")
        #expect(PCodeWorkerActivity.label([api], lead: "") == "Astra 6.3 → OpenAI@work: Astra 6.3 · Editing tests")
    }

    @Test @MainActor func delegateModelsSurviveReplayWithoutRestartingActivity() throws {
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot,
            theme: .make(background: .black, foreground: .white))
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        var active: [PCodeWorkerActivity] = []
        reducer.onWorkerActivity = { active = $0 }
        func start(_ id: String) -> PCodeHostEvent {
            .toolStarted(callID: id, parentCallID: "", name: "delegate_task",
                         detail: "worker", command: "", purpose: "Editing tests")
        }
        func identity(_ id: String, _ model: String) throws -> PCodeHostEvent {
            try #require(PCodeHostEventDecoder.decodeJournalRecord([
                "kind": "WorkerStatus", "call_id": id, "worker_id": id, "model": model,
                "lead": "openai-codex:gpt-6.3-astra", "reason": "Automatic routing",
            ]))
        }
        let neon = try identity("a", "antigravity:gemini-4-neon")
        let opus = try identity("b", "claude:claude-opus-5-5")
        for event in [start("a"), neon, start("a"), start("b"), opus] {
            reducer.apply(event, reveal: false, isLive: true)
        }
        #expect(PCodeWorkerActivity.label(active, lead: "") == "Astra 6.3 → Antigravity: Neon 4 + Claude: Opus 5.5 · 2 workers active")
        reducer.apply(.workerStatus(callID: "b", workerID: "b", question: nil, answered: nil,
                                    status: "done"), reveal: false, isLive: true)
        #expect(PCodeWorkerActivity.label(active, lead: "") == "Astra 6.3 → Antigravity: Neon 4 · Editing tests")
        reducer.apply(.turnEnded(status: .cancelled), reveal: false, isLive: true)
        #expect(active.isEmpty)
        reducer.loadHistory([start("a"), neon, .turnEnded(status: .cancelled)])
        #expect(active.isEmpty)
        guard case .tool(let call, _) = doc.items.first?.payload else { Issue.record("Missing delegate"); return }
        #expect(call.workerIdentity?.displayName == "Antigravity: Neon 4")
        #expect(call.workerIdentity?.help.contains("Automatic routing") == true)
        #expect(call.withFrozenClock(elapsedSeconds: 5).workerIdentity == call.workerIdentity)
    }

    @Test @MainActor func liveAgentCountFollowsRowsAndMissingSummariesNeverShowSuccess() {
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot,
            theme: .make(background: .black, foreground: .white))
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        var counts: [Int] = []
        reducer.onActiveAgentCount = { counts.append($0) }
        let start = PCodeHostEvent.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task",
            detail: "worker · Review", command: "", purpose: "")
        reducer.apply(start, reveal: false, isLive: true)
        reducer.apply(start, reveal: false, isLive: true)
        reducer.apply(.workerStatus(callID: "d1", workerID: "w1", question: nil, answered: nil,
                                    status: "done"), reveal: false, isLive: true)
        #expect(counts == [1])
        reducer.apply(.turnEnded(status: .cancelled), reveal: false, isLive: true)
        #expect(counts == [1, 0])
        guard case .tool(let cancelled, _) = doc.items.first?.payload else { Issue.record("Missing delegate"); return }
        #expect(cancelled.detail.hasSuffix("→ Cancelled"))
        #expect(PCodeToolCardView.glyphStatus(for: cancelled) == .stopped)
        reducer.loadHistory([start])
        guard case .tool(let unresolved, _) = doc.items.first?.payload else { Issue.record("Missing history"); return }
        #expect(PCodeToolCardView.glyphStatus(for: unresolved) == .stopped)
        #expect(counts == [1, 0])
    }

    @Test func runningDelegateShowsInlineTickerAndPreservesTurnEndSpacing() {
        let lastChild = PCodeTranscriptItem(
            id: "call-c2",
            payload: .tool(Self.call(22, "read_file", running: true), isExpanded: false),
            spacingAfter: 28,
            depth: 1)
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.tool("d1", "delegate_task", running: true),
            Self.tool("c1", depth: 1),
            lastChild,
        ]
        let running = Self.project(raw, demoteNotes: false)
        #expect(running.items.map(\.id) == ["turn-1-prompt", "call-d1"])
        #expect(running.items[1].spacingAfter == 28)
        guard case .tool(let dCall, _) = running.items[1].payload else {
            Issue.record("Expected running delegate")
            return
        }
        #expect(dCall.nestedSummary?.activeTicker == "Reading f22.swift")
        #expect(dCall.nestedSummary?.runningCount == 1)
        #expect(PCodeToolCardView.isEffectivelyRunning(dCall))
        #expect(PCodeToolCardView.glyphStatus(for: dCall) == .running)

        // Non-tool nested children stay visible without duplication.
        let nonToolChild = PCodeTranscriptItem(id: "note-child", payload: .note(text: "Sub-agent note", tone: .info), spacingAfter: 6, depth: 1)
        let withNote: [PCodeTranscriptItem] = [
            Self.prompt("2"),
            Self.tool("d1", "delegate_task"),
            Self.tool("c1", depth: 1),
            nonToolChild,
        ]
        let proj = Self.project(withNote, demoteNotes: false)
        #expect(proj.items.filter { $0.id == "note-child" }.count == 1)
    }

    @Test @MainActor func btwStatusDoesNotDemoteAnswerAndRemovingLastToolRestoresProse() {
        // Synthetic `/btw` status rows are never treated as tool calls by `PCodeNarration`.
        let btwRaw: [PCodeTranscriptItem] = [
            PCodeTranscriptItem(id: "btw-a1-prompt", payload: .prompt(label: "", text: "Quick?", isSide: true), spacingAfter: 10),
            Self.prose("btw-a1-md-0-0", "Streaming answer so far..."),
            PCodeTranscriptItem(
                id: "btw-a1-status",
                payload: .tool(Self.call(99, "thinking", running: true), isExpanded: false),
                spacingAfter: 18),
        ]
        let projected = Self.project(btwRaw, groupTools: false, demoteNotes: true)
        #expect(projected.items.map(\.kind) == [.prompt, .prose, .tool])

        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let btwHost = PCodeBtwTranscriptHostView(typography: .shared, theme: theme)
        #expect(btwHost.scrollView.transcriptDocumentView.demoteNotes == false)

        // Removing the trailing tool when `groupTools == false` and `demoteNotes == true`
        // must re-project and restore the preceding message as normal prose.
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.demoteNotes = true
        doc.setItems([
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Checking:"),
            Self.tool("t1"),
        ], pinToBottom: false)
        #expect(doc.items.map(\.kind) == [.prompt, .narration, .tool])
        doc.removeItem(id: "call-t1")
        #expect(doc.items.map(\.kind) == [.prompt, .prose])
    }

    @Test @MainActor func backgroundJobUpdatesInPlaceNeverDimsFinalAnswerAndSurfacesPostTurnFailure() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        let commandsStore = PCodeInspectorCommandsStore()

        func applyBoth(_ event: PCodeHostEvent) {
            reducer.apply(event, reveal: false)
            commandsStore.apply(event)
        }

        applyBoth(.turnStarted(prompt: "Start build", isSide: false, runID: "r1"))
        applyBoth(.message(markdown: "Starting the build in the background."))
        applyBoth(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "building app · make build", command: "make build", purpose: "building app"))
        applyBoth(.toolSummary(
            callID: "bg1",
            parentCallID: "",
            name: "shell",
            detail: "building app · make build → j13 · still running",
            command: "make build",
            failed: false,
            elapsedSeconds: 0.02,
            error: "",
            result: "[j13 · running · pid 100 · 2ms] Started in the background.\nCommand: make build",
            isBackgroundJob: true))
        applyBoth(.message(markdown: "The build is running in the background."))
        applyBoth(.turnEnded(status: .complete))
        doc.layoutSubtreeIfNeeded()

        // The launching row stays running in place across `turnEnded`, at a fixed single-line height.
        #expect(doc.items.map(\.kind) == [.prompt, .narration, .tool, .prose])
        guard case .tool(let runningBg, _) = doc.items[2].payload else {
            Issue.record("Expected running background shell item")
            return
        }
        #expect(runningBg.isRunning)
        #expect(runningBg.isBackgroundJob)
        let bgHeightBefore = doc.layoutEngine.entries[2].height
        let answerYBefore = doc.layoutEngine.entries[3].yOffset

        // Decoded `JobFinished` arriving after `turn_completed` updates `call-bg1` in place:
        // nothing appends beneath the final answer, height is unchanged, and the final answer stays prose.
        guard let decodedFail = PCodeHostEventDecoder.decodeRuntimeEvent(
            kind: "JobFinished",
            fields: [
                "name": "shell",
                "detail": "building app → j13 · exit 1",
                "failed": false,
                "call_id": "",
                "elapsed_seconds": 42.0,
                "command": "make build",
                "result": "build failed\n[j13 · exit 1 · 42s]",
                "execution": "background",
                "exit_code": 1,
            ]
        ) else {
            Issue.record("Expected JobFinished record to decode")
            return
        }
        applyBoth(decodedFail)
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.map(\.kind) == [.prompt, .narration, .tool, .prose])
        #expect(doc.items[3].plainText == "The build is running in the background.")
        guard case .tool(let settledBg, _) = doc.items[2].payload else {
            Issue.record("Expected settled background shell item")
            return
        }
        #expect(!settledBg.isRunning)
        #expect(settledBg.exitCode == 1)
        #expect(settledBg.exitedNonZero)
        #expect(PCodeToolCardView.glyphStatus(for: settledBg) == .failed)
        #expect(abs(doc.layoutEngine.entries[2].height - bgHeightBefore) < 0.5)
        #expect(abs(doc.layoutEngine.entries[3].yOffset - answerYBefore) < 0.5)

        // Post-turn failure surfaces in the commands store & status strip jobs pill.
        #expect(commandsStore.postTurnFailedJobIDs == ["bg1"])
        #expect(PCodeJobsStripPill.label(runningCount: 0, failedCount: 1) == "1 job failed")
        #expect(PCodeJobsStripPill.label(runningCount: 2, failedCount: 1) == "2 jobs · 1 failed")

        // An orphan `JobFinished` with no matching launch row also never appends beneath the answer.
        reducer.apply(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "orphan → j99 · exit 0", command: "", failed: false, elapsedSeconds: 5.0, error: "", result: "[j99 · exit 0 · 5s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        #expect(doc.items.map(\.kind) == [.prompt, .narration, .tool, .prose])

        // Acknowledging or starting the next turn clears the post-turn failure badge.
        commandsStore.clearPostTurnFailedJobs()
        #expect(commandsStore.postTurnFailedJobIDs.isEmpty)
        applyBoth(decodedFail)
        #expect(commandsStore.postTurnFailedJobIDs == ["bg1"])
        applyBoth(.turnStarted(prompt: "Next", isSide: false, runID: "r2"))
        #expect(commandsStore.postTurnFailedJobIDs.isEmpty)
    }

    @Test @MainActor func jobWaitFoldsIntoTheLaunchingRow() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Build", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "building app · make build", command: "make build", purpose: "building app"), reveal: false)
        reducer.apply(.toolSummary(
            callID: "bg1", parentCallID: "", name: "shell",
            detail: "building app · make build → j13 · still running", command: "make build",
            failed: false, elapsedSeconds: 0.02, error: "",
            result: "[j13 · running · pid 100 · 2ms] Started in the background.\nCommand: make build",
            isBackgroundJob: true), reveal: false)

        func launchRow() -> PCodePeekToolCall? {
            guard let idx = doc.indexOfItem(id: "call-bg1"), case .tool(let call, _) = doc.items[idx].payload else { return nil }
            return call
        }
        // The running launch row says what it is doing; the id trails, the launch result is not counted.
        if let row = launchRow() {
            let text = PCodeToolCardView.attributedText(for: row, isExpanded: false, typography: snap, theme: theme)
            #expect(text.string == "$ building app")
            #expect(PCodeToolCardView.trailingMetaText(for: row, isExpanded: false) == "j13")
        } else {
            Issue.record("Expected launch row")
        }

        // The wait draws no row of its own; its stream feeds the launch row.
        reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j13", command: "make build", purpose: "building app"), reveal: false)
        reducer.apply(.commandOutput(callID: "w1", command: "make build", output: "compiling a\ncompiling b"), reveal: false)
        #expect(doc.indexOfItem(id: "call-w1") == nil)
        if let row = launchRow() {
            #expect(row.isRunning)
            #expect(row.streamsOutput)
            #expect(PCodeToolCardView.trailingMetaText(for: row, isExpanded: false) == "j13 · 2 lines")
            let text = PCodeToolCardView.attributedText(for: row, isExpanded: false, typography: snap, theme: theme)
            #expect(text.string == "$ building app")
        } else {
            Issue.record("Expected launch row")
        }

        // The wait's own result adds nothing; the job's exit settles the one row.
        reducer.apply(.toolSummary(
            callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j13 · exit 0", command: "make build",
            failed: false, elapsedSeconds: 4, error: "", result: "compiling b\n[j13 · exit 0 · 4s]",
            isBackgroundJob: false, exitCode: 0), reveal: false)
        #expect(doc.indexOfItem(id: "call-w1") == nil)
        #expect(launchRow()?.isRunning == true)
        // Nobody waits any more, so nothing streams into the row until the job settles it.
        #expect(launchRow()?.streamsOutput == false)
        reducer.apply(.toolSummary(
            callID: "", parentCallID: "", name: "shell", detail: "building app → j13 · exit 0", command: "make build",
            failed: false, elapsedSeconds: 4.2, error: "", result: "compiling a\ncompiling b\n[j13 · exit 0 · 4s]",
            isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        if let row = launchRow() {
            #expect(!row.isRunning)
            let text = PCodeToolCardView.attributedText(for: row, isExpanded: false, typography: snap, theme: theme)
            #expect(text.string == "$ building app")
            // The `[j13 · exit 0 · 4s]` marker line is excluded from the settled count.
            #expect(PCodeToolCardView.trailingMetaText(for: row, isExpanded: false) == "j13 · 2 lines")
        } else {
            Issue.record("Expected launch row")
        }
        #expect(doc.items.filter { $0.kind == .tool }.count == 1)

        // A wait on a job with no running row (already settled) keeps its own row.
        reducer.apply(.toolStarted(callID: "w2", parentCallID: "", name: "wait_for_job", detail: "j13", command: "make build", purpose: "building app"), reveal: false)
        #expect(doc.indexOfItem(id: "call-w2") != nil)
    }

    @Test @MainActor func jobWaitFoldGuardsEdgeCases() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func launch(callID: String, jobID: String, purpose: String) {
            reducer.apply(.toolStarted(callID: callID, parentCallID: "", name: "shell", detail: "\(purpose) · cmd", command: "cmd", purpose: purpose), reveal: false, isLive: true)
            reducer.apply(.toolSummary(
                callID: callID, parentCallID: "", name: "shell",
                detail: "\(purpose) · cmd → \(jobID) · still running", command: "cmd",
                failed: false, elapsedSeconds: 0.01, error: "",
                result: "[\(jobID) · running · pid 10 · 1ms]", isBackgroundJob: true), reveal: false)
        }
        func toolCall(_ id: String) -> PCodePeekToolCall? {
            guard let idx = doc.indexOfItem(id: "call-\(id)"), case .tool(let call, _) = doc.items[idx].payload else { return nil }
            return call
        }

        // 1. Cancelled turn mid-wait clears fold state and resets `streamsOutput` to false.
        reducer.apply(.turnStarted(prompt: "Turn 1", isSide: false, runID: "r1"), reveal: false)
        launch(callID: "bg1", jobID: "j1", purpose: "build")
        // Early `ToolStarted` without job id does not flash a row before the named one folds.
        reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "wait_for_job", detail: "", command: "", purpose: ""), reveal: false)
        #expect(doc.indexOfItem(id: "call-w1") == nil)
        reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j1", command: "cmd", purpose: "build"), reveal: false)
        #expect(doc.indexOfItem(id: "call-w1") == nil)
        // More than `maxCommandOutputLines` lines reports the real uncapped count in trailing meta.
        let bigStream = (1...120).map { "step \($0)" }.joined(separator: "\n")
        reducer.apply(.commandOutput(callID: "w1", command: "cmd", output: bigStream), reveal: false)
        #expect(toolCall("bg1")?.streamsOutput == true)
        #expect(toolCall("bg1").flatMap { PCodeToolCardView.trailingMetaText(for: $0, isExpanded: false) } == "j1 · 120 lines")
        // Interrupting the turn before w1 gets its summary quiets bg1 back to one line.
        reducer.apply(.turnEnded(status: .cancelled), reveal: false)
        #expect(toolCall("bg1")?.isRunning == true)
        #expect(toolCall("bg1")?.streamsOutput == false)

        // 2. Cross-turn waits update the original job without growing a live line above the answer.
        reducer.apply(.turnStarted(prompt: "Turn 2", isSide: false, runID: "r2"), reveal: false)
        reducer.apply(.toolStarted(callID: "w2", parentCallID: "", name: "wait_for_job", detail: "j1", command: "cmd", purpose: "build"), reveal: false)
        reducer.apply(.commandOutput(callID: "w2", command: "cmd", output: "next turn"), reveal: false)
        #expect(doc.indexOfRawItem(id: "call-w2") == nil)
        #expect(toolCall("bg1")?.output == "next turn")
        #expect(toolCall("bg1")?.streamsOutput == false)
        reducer.apply(.toolSummary(callID: "w2", parentCallID: "", name: "wait_for_job", detail: "j1 · exit 0", command: "cmd", failed: false, elapsedSeconds: 1, error: "", result: "[j1 · exit 0 · 1s]", isBackgroundJob: false, exitCode: 0, outcome: "success"), reveal: false)
        reducer.apply(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "build → j1 · exit 0", command: "cmd", failed: false, elapsedSeconds: 5, error: "", result: "[j1 · exit 0 · 5s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)

        // 3. Exit 127 / signal death (`failed: true`, `outcome: "success"`) does not create a duplicate row;
        //    an actual helper error (`outcome: "error"`) DOES show its own row.
        reducer.apply(.turnStarted(prompt: "Turn 3", isSide: false, runID: "r3"), reveal: false)
        launch(callID: "bg2", jobID: "j2", purpose: "missing bin")
        reducer.apply(.toolStarted(callID: "w3", parentCallID: "", name: "wait_for_job", detail: "j2", command: "nope", purpose: "missing bin"), reveal: false)
        reducer.apply(.toolSummary(
            callID: "w3", parentCallID: "", name: "wait_for_job", detail: "j2 · exit 127", command: "nope",
            failed: true, elapsedSeconds: 0.2, error: "exit 127", result: "[j2 · exit 127 · 0.2s]",
            isBackgroundJob: false, exitCode: 127, outcome: "success", purpose: "missing bin"), reveal: false)
        #expect(doc.indexOfItem(id: "call-w3") == nil)
        reducer.apply(.toolSummary(
            callID: "", parentCallID: "", name: "shell", detail: "missing bin → j2 · exit 127", command: "nope",
            failed: true, elapsedSeconds: 0.2, error: "", result: "[j2 · exit 127 · 0.2s]",
            isBackgroundJob: true, exitCode: 127, isJobFinished: true), reveal: false)
        #expect(toolCall("bg2")?.isRunning == false)
        #expect(toolCall("bg2")?.exitCode == 127)

        // 4. Two concurrent waits keep `streamsOutput` true until both finish, and `job_output`
        //    on a running job folds without adding a row.
        launch(callID: "bg3", jobID: "j3", purpose: "concurrent")
        reducer.apply(.toolStarted(callID: "jo1", parentCallID: "", name: "job_output", detail: "j3", command: "cmd", purpose: "concurrent"), reveal: false)
        reducer.apply(.toolSummary(callID: "jo1", parentCallID: "", name: "job_output", detail: "j3 · still running", command: "cmd", failed: false, elapsedSeconds: 0.01, error: "", result: "[j3 · running · pid 10 · 1s]", isBackgroundJob: false, outcome: "success"), reveal: false)
        #expect(doc.indexOfItem(id: "call-jo1") == nil)
        #expect(toolCall("bg3")?.streamsOutput == false)

        reducer.apply(.toolStarted(callID: "wc1", parentCallID: "", name: "wait_for_job", detail: "j3", command: "cmd", purpose: "concurrent"), reveal: false)
        reducer.apply(.toolStarted(callID: "wc2", parentCallID: "", name: "wait_for_job", detail: "j3", command: "cmd", purpose: "concurrent"), reveal: false)
        reducer.apply(.commandOutput(callID: "wc1", command: "cmd", output: "tick 1"), reveal: false)
        #expect(toolCall("bg3")?.streamsOutput == true)
        reducer.apply(.toolSummary(callID: "wc1", parentCallID: "", name: "wait_for_job", detail: "j3 · still running", command: "cmd", failed: false, elapsedSeconds: 1, error: "", result: "[j3 · running · pid 10 · 1s]", isBackgroundJob: false, outcome: "success"), reveal: false)
        #expect(toolCall("bg3")?.streamsOutput == true)
        // Watched stream (`job:j3`) updates output without disrupting the active wait.
        reducer.apply(.commandOutput(callID: "job:j3", command: "cmd", output: "tick 2"), reveal: false)
        #expect(toolCall("bg3")?.streamsOutput == true)
        // `JobFinished` arriving BEFORE wc2's summary settles bg3 and drops wc2's late stream/summary.
        reducer.apply(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "concurrent → j3 · exit 0", command: "cmd", failed: false, elapsedSeconds: 2, error: "", result: "tick 2\n[j3 · exit 0 · 2s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        reducer.apply(.commandOutput(callID: "wc2", command: "cmd", output: "stale"), reveal: false)
        reducer.apply(.toolSummary(callID: "wc2", parentCallID: "", name: "wait_for_job", detail: "j3 · exit 0", command: "cmd", failed: false, elapsedSeconds: 2, error: "", result: "tick 2\n[j3 · exit 0 · 2s]", isBackgroundJob: false, exitCode: 0, outcome: "success"), reveal: false)
        #expect(doc.indexOfItem(id: "call-wc1") == nil)
        #expect(doc.indexOfItem(id: "call-wc2") == nil)
        #expect(toolCall("bg3")?.isRunning == false)
        #expect(toolCall("bg3")?.output == "tick 2\n[j3 · exit 0 · 2s]")

        // 5. Nested sub-agent wait (`parentCallID` non-empty) never folds into a main-session job.
        launch(callID: "bg4", jobID: "j4", purpose: "main job")
        reducer.apply(.toolStarted(callID: "del1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolStarted(callID: "nw1", parentCallID: "del1", name: "wait_for_job", detail: "j4", command: "sub", purpose: "sub wait"), reveal: false)
        doc.toggleExpansionForAccessibility(id: "call-del1")
        #expect(doc.indexOfItem(id: "call-nw1") != nil)

        // 6. A distant wait and watch share the launch clock without resizing the row.
        for i in 1...(PCodeTranscriptEventReducer.jobWaitFoldReach + 1) {
            reducer.apply(.toolSummary(callID: "pad\(i)", parentCallID: "", name: "read_file", detail: "f\(i).swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        }
        let originalStart = toolCall("bg4")?.startedAt
        #expect(originalStart != nil)
        reducer.apply(.toolStarted(callID: "wfar", parentCallID: "", name: "wait_for_job", detail: "j4", command: "cmd", purpose: "main job"), reveal: false, isLive: true)
        #expect(doc.indexOfRawItem(id: "call-wfar") == nil)
        reducer.apply(.commandOutput(callID: "wfar", command: "cmd", output: "wait tick"), reveal: false, isLive: true)
        #expect(doc.indexOfRawItem(id: "call-wfar") == nil)
        #expect(toolCall("bg4")?.output == "wait tick")
        reducer.apply(.commandOutput(callID: "job:j4", command: "cmd", output: "watch tick"), reveal: false, isLive: true)
        #expect(doc.indexOfRawItem(id: "call-job:j4") == nil)
        #expect(toolCall("bg4")?.output == "watch tick")
        #expect(toolCall("bg4")?.startedAt == originalStart)
        #expect(toolCall("bg4")?.streamsOutput == false)

        // 7. History replay folds identically to live events.
        reducer.apply(.history([
            .turnStarted(prompt: "Replay", isSide: false, runID: "rh"),
            .toolStarted(callID: "hbg", parentCallID: "", name: "shell", detail: "build · make", command: "make", purpose: "build"),
            .toolSummary(callID: "hbg", parentCallID: "", name: "shell", detail: "build · make → j9 · still running", command: "make", failed: false, elapsedSeconds: 0.01, error: "", result: "[j9 · running · pid 99 · 1ms]", isBackgroundJob: true),
            .turnEnded(status: .complete),
            .turnStarted(prompt: "Collect", isSide: false, runID: "rh2"),
            .toolStarted(callID: "hw", parentCallID: "", name: "wait_for_job", detail: "j9", command: "make", purpose: "build"),
            .toolSummary(callID: "hw", parentCallID: "", name: "wait_for_job", detail: "j9 · exit 0", command: "make", failed: false, elapsedSeconds: 3, error: "", result: "done\n[j9 · exit 0 · 3s]", isBackgroundJob: false, exitCode: 0, outcome: "success"),
            .toolSummary(callID: "", parentCallID: "", name: "shell", detail: "build → j9 · exit 0", command: "make", failed: false, elapsedSeconds: 3, error: "", result: "done\n[j9 · exit 0 · 3s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true),
            .turnEnded(status: .complete),
        ]), reveal: false)
        #expect(doc.indexOfItem(id: "call-hw") == nil)
        #expect(doc.items.filter { $0.kind == .tool }.count == 1)
        #expect(toolCall("hbg")?.isRunning == false)
    }

    @Test @MainActor func settledNestedToolGroupIsQuietWithConstantRowHeight() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let okCall = Self.call(1, "read_file")
        let failCall = Self.call(2, "shell", failed: true)

        // Active nested group (e.g. under `run_workflow`) keeps its live 1-row window.
        let windowed = PCodeToolGroupPayload(
            entries: [PCodeToolGroupEntry(id: "c1", content: .tool(okCall), depth: 1)],
            isExpanded: false,
            windowRows: 1)
        #expect(windowed.windowEntries.count == 1)

        // Settled nested group (windowRows == 0, runningCount == 0) is quiet at the one
        // summary-line height every group row uses, so settling never alters its height.
        let settled = PCodeToolGroupPayload(
            entries: [
                PCodeToolGroupEntry(id: "c1", content: .tool(okCall), depth: 1),
                PCodeToolGroupEntry(id: "c2", content: .tool(failCall), depth: 1),
            ],
            isExpanded: false,
            windowRows: 0)
        #expect(PCodeToolGroupCardView.glyphStatus(for: settled) == .attention)

        let card = PCodeToolGroupCardView()
        let attr = PCodeToolGroupCardView.attributedText(for: settled, typography: snap, theme: theme)
        let height = card.configure(
            payload: settled,
            attributedText: attr,
            width: 500,
            lineHeight: PCodeToolGroupCardView.lineHeight(snap),
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(card.layer?.backgroundColor == nil)
        #expect(abs(height - PCodeToolGroupCardView.rowHeight) < 1)
    }

    /// A row folding in never lights the group up. With the setting on, the summary
    /// cross-fades to its new text; off, it just changes.
    @Test @MainActor func foldingARowInCrossFadesTheSummaryOnlyWhenAsked() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        func payload(count: Int, pulse: UInt64) -> PCodeToolGroupPayload {
            PCodeToolGroupPayload(
                entries: (1...count).map {
                    PCodeToolGroupEntry(id: "c\($0)", content: .tool(Self.call($0, "read_file")), depth: 0)
                },
                isExpanded: false,
                absorbPulse: pulse)
        }
        func configure(_ card: PCodeToolGroupCardView, _ payload: PCodeToolGroupPayload, fade: Bool) {
            _ = card.configure(
                payload: payload,
                groupID: "g",
                attributedText: PCodeToolGroupCardView.attributedText(for: payload, typography: snap, theme: theme),
                width: 500,
                lineHeight: PCodeToolGroupCardView.lineHeight(snap),
                theme: theme,
                selectedRange: nil,
                onToggle: {},
                fadeSummaryOnAbsorb: fade)
        }
        let motionAllowed = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        let plain = PCodeToolGroupCardView()
        configure(plain, payload(count: 1, pulse: 0), fade: false)
        configure(plain, payload(count: 2, pulse: 1), fade: false)
        #expect(!plain.isSummaryFadeInFlight)

        let fading = PCodeToolGroupCardView()
        configure(fading, payload(count: 1, pulse: 0), fade: true)
        // The first configure is not a fold, and neither is one with the pulse unchanged.
        #expect(!fading.isSummaryFadeInFlight)
        configure(fading, payload(count: 1, pulse: 0), fade: true)
        #expect(!fading.isSummaryFadeInFlight)
        configure(fading, payload(count: 2, pulse: 1), fade: true)
        #expect(fading.isSummaryFadeInFlight == motionAllowed)

        fading.resetForTranscriptReuse()
        #expect(!fading.isSummaryFadeInFlight)
    }

    @Test @MainActor func backgroundJobEdgeCasesPreserveHeightAndIsolation() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        let commandsStore = PCodeInspectorCommandsStore()

        func applyBoth(_ event: PCodeHostEvent) {
            reducer.apply(event, reveal: false)
            commandsStore.apply(event)
        }

        // 1. A background job stacks with its collapsed neighbours whether running or settled,
        // so settling in place keeps spacing (and later row yOffsets) 100% constant.
        applyBoth(.turnStarted(prompt: "Build", isSide: false, runID: "r1"))
        applyBoth(.toolSummary(callID: "r0", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false))
        applyBoth(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "make build", command: "make build", purpose: "build", isBackgroundJob: true))
        applyBoth(.toolSummary(callID: "bg1", parentCallID: "", name: "shell", detail: "make build → j1 · still running", command: "make build", failed: false, elapsedSeconds: 0.01, error: "", result: "[j1 · running · pid 10 · 1ms]", isBackgroundJob: true))

        // 2. A sub-agent's nested background shell also numbered `j1` must NOT hijack main-session
        // `j1` and must NOT leave the finished sub-agent spinning after `turnEnded`.
        applyBoth(.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", purpose: ""))
        applyBoth(.toolStarted(callID: "w1", parentCallID: "d1", name: "shell", detail: "nested bg", command: "nested bg", purpose: "", isBackgroundJob: true))
        applyBoth(.toolSummary(callID: "w1", parentCallID: "d1", name: "shell", detail: "nested bg → j1 · still running", command: "nested bg", failed: false, elapsedSeconds: 0.01, error: "", result: "[j1 · running · pid 20 · 1ms]", isBackgroundJob: true))
        // Expanding the sub-agent while running keeps it expanded even when ToolSummary has empty output.
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.indexOfItem(id: "call-w1") != nil)
        applyBoth(.toolSummary(callID: "d1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", failed: false, elapsedSeconds: 2.0, error: "", result: nil, isBackgroundJob: false))
        #expect(doc.indexOfItem(id: "call-w1") != nil)
        // Collapsing back still works (no polluted expandedGroupIDs after revealItem).
        #expect(doc.revealItem(callID: "w1"))
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.indexOfItem(id: "call-w1") == nil)

        applyBoth(.message(markdown: "Final answer."))
        applyBoth(.turnEnded(status: .complete))
        doc.layoutSubtreeIfNeeded()

        // Sub-agent settled cleanly (not stuck spinning on nested w1).
        if let dIdx = doc.indexOfItem(id: "call-d1"), case .tool(let dCall, _) = doc.items[dIdx].payload {
            #expect(!PCodeToolCardView.isEffectivelyRunning(dCall))
        } else {
            Issue.record("Expected delegate item")
        }

        let r0SpacingBefore = doc.items[1].spacingAfter
        let bgSpacingBefore = doc.items[2].spacingAfter
        let answerIdx = doc.items.count - 1
        let answerYBefore = doc.layoutEngine.entries[answerIdx].yOffset
        // The read, the job and the sub-agent are a run of collapsed rows: flush.
        #expect(r0SpacingBefore == 0)
        #expect(bgSpacingBefore == 0)

        // 3. Watched-job CommandOutput (`job:j1`) updates `call-bg1` in place and dropOutput
        // does not prematurely settle it; unknown `job:j99` never appends a row.
        applyBoth(.commandOutput(callID: "job:j1", command: "make build", output: "compiling..."))
        applyBoth(.commandOutput(callID: "job:j99", command: "other", output: "noise"))
        applyBoth(.dropOutput(callID: "job:j1"))
        applyBoth(.dropOutput(callID: "bg1"))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.last?.plainText == "Final answer.")
        if case .tool(let stillRunning, _) = doc.items[2].payload {
            #expect(stillRunning.isRunning)
            #expect(stillRunning.output == "compiling...")
        }
        #expect(abs(doc.layoutEngine.entries[answerIdx].yOffset - answerYBefore) < 0.5)

        // 4. Main-session `JobFinished` for `j1` settles `call-bg1` (not nested `w1`), with 0pt shift,
        // and clears `j1` so a later orphan `JobFinished` for `j1` cannot overwrite `call-bg1`.
        applyBoth(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "build → j1 · exit 0", command: "make build", failed: false, elapsedSeconds: 10, error: "", result: "ok\n[j1 · exit 0 · 10s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items[1].spacingAfter == r0SpacingBefore)
        #expect(doc.items[2].spacingAfter == bgSpacingBefore)
        #expect(abs(doc.layoutEngine.entries[answerIdx].yOffset - answerYBefore) < 0.5)
        if case .tool(let settledBg, _) = doc.items[2].payload {
            #expect(!settledBg.isRunning)
            #expect(settledBg.exitCode == 0)
        }
        applyBoth(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "restarted j1 → j1 · exit 2", command: "other", failed: true, elapsedSeconds: 1, error: "boom", result: "[j1 · exit 2 · 1s]", isBackgroundJob: true, exitCode: 2, isJobFinished: true))
        if case .tool(let unchangedBg, _) = doc.items[2].payload {
            #expect(!unchangedBg.failed)
            #expect(unchangedBg.exitCode == 0)
        }

        // 5. Replaying an incomplete history resets `turnActive` to false and does not pre-light
        // historical failures, while subsequent live post-turn failures DO surface.
        let store2 = PCodeInspectorCommandsStore()
        store2.apply(.history([
            .turnStarted(prompt: "Old", isSide: false, runID: "old"),
            .turnEnded(status: .complete),
            .toolSummary(callID: "", parentCallID: "", name: "shell", detail: "old fail → j1 · exit 1", command: "old", failed: false, elapsedSeconds: 1, error: "", result: "[j1 · exit 1 · 1s]", isBackgroundJob: true, exitCode: 1, isJobFinished: true),
            .turnStarted(prompt: "Interrupted", isSide: false, runID: "crashed"),
        ]))
        #expect(store2.postTurnFailedJobIDs.isEmpty)
        store2.apply(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "live fail → j2 · exit 1", command: "live", failed: false, elapsedSeconds: 2, error: "", result: "[j2 · exit 1 · 2s]", isBackgroundJob: true, exitCode: 1, isJobFinished: true))
        #expect(store2.postTurnFailedJobIDs.count == 1)
    }

    private static func steering(_ id: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "turn-1-steer-\(id)",
            payload: .prompt(label: "", text: "What does that leave?", isSide: false),
            spacingAfter: 12,
            isMainTurnPrompt: false)
    }

    @Test func replyToSteeringStaysAnAnswerWhenTheModelGoesBackToWork() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Dropping it now."),
            Self.tool("t1"),
            Self.steering("s1"),
            Self.prose("turn-1-md-b-0", "Here is where that leaves things."),
            Self.prose("turn-1-md-b-1", "Now rerunning."),
            Self.tool("t2"),
            Self.prose("turn-1-md-c-0", "Checking the output."),
            Self.tool("t3"),
            Self.prose("turn-1-md-d-0", "Done."),
        ]
        let projected = Self.project(raw, groupTools: false)
        // The reply keeps both of its rows; the notes on either side of it still fold.
        #expect(projected.items.map(\.id) == [
            "turn-1-prompt", "narration-turn-1-md-a", "call-t1", "turn-1-steer-s1",
            "turn-1-md-b-0", "turn-1-md-b-1", "call-t2", "narration-turn-1-md-c", "call-t3", "turn-1-md-d-0",
        ])
        #expect(projected.narrationIDByRawItemID["turn-1-md-b-0"] == nil)
    }

    @Test func aMessageSentToTheUserIsNeverANote() {
        // `message_user`: no question before it, a tool call between, work after it.
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Looking."),
            Self.tool("t1"),
            Self.prose("turn-1-told-b-0", "The cache is the cause."),
            Self.prose("turn-1-told-b-1", "Details follow."),
            Self.tool("t2"),
            Self.prose("turn-1-md-c-0", "Done."),
        ]
        let projected = Self.project(raw, groupTools: false)
        #expect(projected.items.map(\.id) == [
            "turn-1-prompt", "narration-turn-1-md-a", "call-t1",
            "turn-1-told-b-0", "turn-1-told-b-1", "call-t2", "turn-1-md-c-0",
        ])
    }

    @Test func messagesToTheUserCarryTheirMarkFromTheHostAndOnReplay() {
        let fields: [String: Any] = ["text": "Hi", "markdown": "Hi", "phase": "to_user"]
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "TextDelta", fields: fields) == .textDelta("Hi", toUser: true))
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "Message", fields: fields) == .message(markdown: "Hi", toUser: true))
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "Message", fields: ["markdown": "Hi", "phase": "commentary"])
            == .message(markdown: "Hi"))

        let turn = PCodePeekTurn(
            id: 1, prompt: "Go",
            blocks: [.markdown(id: 1, text: "Found it.", toUser: true), .markdown(id: 2, text: "Done.")],
            status: .complete, side: false)
        let ids = PCodeTranscriptItem.flatten(turns: [turn]).compactMap(PCodeNarration.messageID(for:))
        #expect(Set(ids).sorted() == ["turn-1-md-2", "turn-1-told-1"])
    }

    @Test @MainActor func aStreamedMessageToTheUserStaysInFullWhenTheTurnFolds() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 520)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = true
        doc.demoteNotes = true
        doc.foldsFinishedWork = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        func run(_ id: String) {
            reducer.apply(.toolStarted(callID: id, parentCallID: "", name: "shell", detail: id, command: id, purpose: ""), reveal: false)
            reducer.apply(.toolSummary(callID: id, parentCallID: "", name: "shell", detail: id, command: id, failed: false, elapsedSeconds: 1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        }
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Looking."), reveal: false)
        run("a")
        // A provider can open a text part and leave it blank.
        reducer.apply(.textDelta(""), reveal: false)
        reducer.apply(.textDelta("The cache is ", toUser: true), reveal: false)
        reducer.apply(.textDelta("the cause.", toUser: true), reveal: false)
        reducer.apply(.message(markdown: "The cache is the cause.", toUser: true), reveal: false)
        run("b")
        reducer.apply(.message(markdown: "Done."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()

        let prose = doc.items.filter { $0.kind == .prose }.map(\.plainText)
        #expect(prose == ["The cache is the cause.", "Done."])
    }

    @Test func messageAfterSteeringIsANoteOnceAToolCallCameFirst() {
        // The model answered the steering with a tool call, so the text after it is a note
        // like any other. A sub-agent's nested call in the gap is not the model's own.
        let carriedOn = Self.project([
            Self.prompt("1"),
            Self.steering("s1"),
            Self.tool("t1"),
            Self.prose("turn-1-md-a-0", "Looking further."),
            Self.tool("t2"),
            Self.prose("turn-1-md-b-0", "Done."),
        ], groupTools: false)
        #expect(carriedOn.items.map(\.kind) == [.prompt, .prompt, .tool, .narration, .tool, .prose])

        let nestedInGap = Self.project([
            Self.prompt("1"),
            Self.steering("s1"),
            Self.tool("n1", depth: 1),
            Self.prose("turn-1-md-a-0", "Yes, and here is why."),
            Self.tool("t2"),
            Self.prose("turn-1-md-b-0", "Done."),
        ], groupTools: false)
        #expect(nestedInGap.items.map(\.kind) == [.prompt, .prompt, .tool, .prose, .tool, .prose])

        // A stand-in for a message the host has not echoed yet is not steering the model
        // has seen, so the note after it folds now rather than when the echo replaces it.
        let standIn = PCodeTranscriptItem(
            id: "\(PCodeLocalPrompt.idPrefix)1",
            payload: .prompt(label: "", text: "Queued", isSide: false),
            spacingAfter: 12,
            isMainTurnPrompt: false)
        let unsent = Self.project([
            Self.prompt("1"),
            standIn,
            Self.prose("turn-1-md-a-0", "Still looking."),
            Self.tool("t2"),
            Self.prose("turn-1-md-b-0", "Done."),
        ], groupTools: false)
        #expect(unsent.items.map(\.kind) == [.prompt, .prompt, .narration, .tool, .prose])

        // Two steering messages before one reply keep that one reply.
        let twoSteers = Self.project([
            Self.prompt("1"),
            Self.steering("s1"),
            Self.steering("s2"),
            Self.prose("turn-1-md-a-0", "Answering both."),
            Self.tool("t2"),
            Self.prose("turn-1-md-b-0", "Done."),
        ], groupTools: false)
        #expect(twoSteers.items.map(\.kind) == [.prompt, .prompt, .prompt, .prose, .tool, .prose])
    }

    @Test @MainActor func liveSteeringReplyIsNotDemotedByTheToolsAfterIt() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.demoteNotes = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Fix it", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Looking."), reveal: false)
        reducer.apply(.toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "make", command: "make", purpose: ""), reveal: false)
        reducer.apply(.user(text: "where does that leave us?"), reveal: false)
        reducer.apply(.message(markdown: "It leaves three reasons."), reveal: false)
        reducer.apply(.toolStarted(callID: "c2", parentCallID: "", name: "shell", detail: "rerun", command: "rerun", purpose: ""), reveal: false)

        let kinds = doc.items.filter { $0.kind == .prose || $0.kind == .narration }.map(\.kind)
        #expect(kinds == [.narration, .prose])
        #expect(doc.items.contains { $0.plainText == "It leaves three reasons." && $0.kind == .prose })
    }

    @Test @MainActor func workStretchCollapsesInterleavedNotesAndToolsAndExpandsFlat() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 520)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        doc.autoExpand = [] // Exercise disclosure manually.
        reducer.apply(.turnStarted(prompt: "Clean up sidebar", isSide: false, runID: "r1"), reveal: false)
        // Step 1: 4 reads + 2 searches
        for i in 1...4 {
            reducer.apply(.toolSummary(callID: "r\(i)", parentCallID: "", name: "read_file", detail: "f\(i).swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        }
        for i in 1...2 {
            reducer.apply(.toolSummary(callID: "s\(i)", parentCallID: "", name: "search_files", detail: "q\(i)", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        }
        reducer.apply(.message(markdown: "Now the grouping file edits."), reveal: false)
        // Step 2: 1 lone edit
        reducer.apply(.toolSummary(callID: "e1", parentCallID: "", name: "edit_file", detail: "PCodeSidebarGrouping.swift", command: "", failed: false, elapsedSeconds: 0.02, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Now the tests."), reveal: false)
        // Step 3: 3 shells
        for i in 1...3 {
            reducer.apply(.toolSummary(callID: "sh\(i)", parentCallID: "", name: "shell", detail: "swift test \(i)", command: "swift test \(i)", failed: false, elapsedSeconds: 0.5, error: "", result: nil, isBackgroundJob: false), reveal: false)
        }
        // Trailing active rows stay visible below the single work row.
        reducer.apply(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "pushing master · git push", command: "git push", purpose: "pushing master"), reveal: false)
        reducer.apply(.toolSummary(
            callID: "bg1", parentCallID: "", name: "shell", detail: "pushing master · git push → j25 · still running",
            command: "git push", failed: false, elapsedSeconds: 0.01, error: "", result: "[j25 · running · pid 10 · 1ms]", isBackgroundJob: true), reveal: false)
        reducer.apply(.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", purpose: "reviewing"), reveal: false)
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .tool])
        #expect(doc.items[1].id == "work-group-call-r1")
        guard case .toolGroup(let payload) = doc.items[1].payload else {
            Issue.record("Expected collapsed work group")
            return
        }
        #expect(payload.isWorkGroup)
        #expect(payload.noteCount == 2)
        #expect(payload.totalCount == 10)
        // Edits are prioritized ahead of reads/shells on the collapsed summary, omitting `+N more`.
        #expect(payload.plainSummaryText == "10 tools · 1 edit · 4 reads · 3 shells · 2 notes")
        #expect(payload.fullSummaryText == "10 tools · 1 edit · 4 reads · 3 shells · 2 searches · 2 notes")

        // Unread "New" divider targeting the first response item resolves onto the collapsed work group.
        doc.showNewDivider(after: PCodeNewDivider.Position(prompts: 1, complete: false), scroll: false)
        let divider = try #require(doc.subviews.compactMap { $0 as? PCodeNewDividerView }.first)
        #expect(!divider.isHidden)
        #expect(divider.frame.midY <= doc.layoutEngine.entries[1].yOffset + 0.5)

        // Expanding mounts notes and every call at depth 1: the inner tool groups flatten
        // into the work group instead of repeating their own summary headers.
        doc.toggleExpansionForAccessibility(id: "work-group-call-r1")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [
            "stream-turn-1-prompt",
            "work-group-call-r1",
            "call-r1", "call-r2", "call-r3", "call-r4", "call-s1", "call-s2",
            "narration-host-msg-1",
            "call-e1",
            "narration-host-msg-2",
            "call-sh1", "call-sh2", "call-sh3",
            "call-bg1",
            "call-d1",
        ])
        for idx in 2...13 {
            #expect(doc.items[idx].depth == 1)
        }
        #expect(doc.items[14].depth == 0)
        #expect(doc.items[15].depth == 0)

        // Collapsing the work group tucks everything back; `revealItem` re-expands it to reach
        // a call from a flattened group (`call-r3`) and a lone tool (`call-e1`).
        doc.toggleExpansionForAccessibility(id: "work-group-call-r1")
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .tool])
        #expect(doc.revealItem(callID: "r3"))
        #expect(doc.indexOfItem(id: "call-r3") != nil)
        #expect(doc.items.first { $0.id == "call-r3" }?.depth == 1)

        doc.toggleExpansionForAccessibility(id: "work-group-call-r1")
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .tool])
        #expect(doc.revealItem(callID: "e1"))
        #expect(doc.indexOfItem(id: "call-e1") != nil)
        #expect(doc.items.first { $0.id == "call-e1" }?.depth == 1)
    }

    @Test @MainActor func singleRunWorkGroupFlattensRedundantInnerGroupAndKeepsExpandedHeaderBorderless() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = [.edits]
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Update tests", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Update the two lifecycle tests whose expectations changed:"), reveal: false)
        reducer.apply(.toolSummary(callID: "sh1", parentCallID: "", name: "shell", detail: "rg -n 'func test'", command: "rg -n 'func test'", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "Tests.swift", operation: "edit", patch: "+1", added: 14, removed: 3, truncated: false), reveal: false)
        reducer.apply(.editCompleted(callID: "e2", parentCallID: "", path: "host.py", operation: "edit", patch: "+1", added: 1, removed: 0, truncated: false), reveal: false)
        doc.layoutSubtreeIfNeeded()

        // Single work group header; no duplicate inner `tool-group-call-sh1` header row.
        let groupItems = doc.items.filter { $0.kind == .toolGroup }
        #expect(groupItems.count == 1)
        let workItem = try #require(groupItems.first)
        #expect(workItem.id == "work-group-narration-host-msg-1")
        #expect(doc.items.map(\.id) == [
            "stream-turn-1-prompt",
            "work-group-narration-host-msg-1",
            "narration-host-msg-1",
            "call-sh1",
            "call-e1",
            "call-e2",
        ])
        #expect(doc.items[2...5].allSatisfy { $0.depth == 1 })

        guard case .toolGroup(let payload) = workItem.payload else {
            Issue.record("Expected work group payload")
            return
        }
        #expect(payload.isExpanded)
        #expect(payload.plainSummaryText == "3 tools · 2 edits · 1 shell · 1 note")
        // Hover peek steps list the individual entries rather than repeating the same summary.
        let peekText = PCodeRowPeekContent.group(payload, typography: snap, theme: theme).string
        #expect(peekText.contains("Tests.swift"))
        #expect(peekText.contains("host.py"))

        // Expanded group header stays borderless and hugs its summary text on hover.
        let card = PCodeToolGroupCardView()
        let width: CGFloat = 600
        _ = card.configure(
            payload: payload,
            attributedText: PCodeToolGroupCardView.attributedText(for: payload, typography: snap, theme: theme),
            width: width,
            lineHeight: PCodeToolGroupCardView.lineHeight(snap),
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(card.layer?.borderWidth == 0)
        #expect(card.layer?.backgroundColor == nil)
        #expect(card.hoverRegionContains(CGPoint(x: card.hugRect.midX, y: card.hugRect.midY)))
        #expect(!card.hoverRegionContains(CGPoint(x: width - 10, y: card.hugRect.midY)))

        // With `autoExpand = []`, one click opens the note and all three tools at depth 1,
        // and collapsing + `revealItem` reaches a flattened call directly at depth 1.
        doc.autoExpand = []
        #expect(doc.items.map(\.id) == ["stream-turn-1-prompt", "work-group-narration-host-msg-1"])
        #expect(doc.revealItem(callID: "e1"))
        #expect(doc.items.first { $0.id == "call-e1" }?.depth == 1)
        doc.toggleExpansionForAccessibility(id: "work-group-narration-host-msg-1")
        #expect(doc.items.map(\.id) == ["stream-turn-1-prompt", "work-group-narration-host-msg-1"])
        doc.toggleExpansionForAccessibility(id: "work-group-narration-host-msg-1")
        #expect(doc.items.map(\.id) == [
            "stream-turn-1-prompt",
            "work-group-narration-host-msg-1",
            "narration-host-msg-1",
            "call-sh1",
            "call-e1",
            "call-e2",
        ])
        #expect(doc.items[2...5].allSatisfy { $0.depth == 1 })

        // Growing a second tool run while manually expanded keeps the earlier run visible instead
        // of collapsing it behind the newly materialized inner tool group.
        reducer.apply(.message(markdown: "Verify results."), reveal: false)
        reducer.apply(.toolSummary(callID: "sh2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", failed: false, elapsedSeconds: 0.2, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        #expect(doc.indexOfItem(id: "call-e1") != nil)
        #expect(doc.indexOfItem(id: "tool-group-call-sh1") == nil)
        #expect(doc.items.first { $0.id == "call-sh1" }?.depth == 1)

        // Toggling Thinking on/off across a thinking separator preserves visibility of split
        // flattened single-run work groups cleanly.
        doc.setItems([], pinToBottom: false)
        doc.setShowThinking(false, animate: false)
        reducer.apply(.turnStarted(prompt: "Split check", isSide: false, runID: "r2"), reveal: false)
        reducer.apply(.message(markdown: "Step A."), reveal: false)
        reducer.apply(.toolSummary(callID: "a1", parentCallID: "", name: "read_file", detail: "a1.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "a2", parentCallID: "", name: "read_file", detail: "a2.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.thinking(text: "Switching to step B.", elapsedSeconds: 0.2), reveal: false)
        reducer.apply(.message(markdown: "Step B."), reveal: false)
        reducer.apply(.toolSummary(callID: "b1", parentCallID: "", name: "read_file", detail: "b1.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "b2", parentCallID: "", name: "read_file", detail: "b2.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        let mergedWorkID = try #require(doc.items.first { $0.id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) }?.id)
        doc.toggleExpansionForAccessibility(id: mergedWorkID)
        doc.setShowThinking(true, animate: false)
        #expect(doc.items.filter { $0.id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) }.count == 2)
        #expect(!doc.items.contains { $0.id.hasPrefix("tool-group-") })
        #expect(doc.items.first { $0.id == "call-a1" }?.depth == 1)
        #expect(doc.items.first { $0.id == "call-b1" }?.depth == 1)
        doc.setShowThinking(false, animate: false)
        #expect(doc.items.filter { $0.id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) }.count == 1)
        #expect(doc.isItemExpanded(id: mergedWorkID))
    }

    @Test @MainActor func workGroupAutoOpensWhenChildWasExpandedAndHonorsLaterCollapse() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "First paragraph.\n\nSecond paragraph."), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: false)

        // Reader expands the demoted note while t1 is still running.
        guard let noteID = doc.items.first(where: { $0.kind == .narration })?.id else {
            Issue.record("Expected narration item")
            return
        }
        doc.toggleExpansionForAccessibility(id: noteID)
        #expect(doc.items.contains { $0.kind == .prose })

        // t1 settles and forms a new work group: it auto-opens so the expanded note stays visible.
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        let workID = "work-group-\(noteID)"
        if let wg = doc.item(withID: workID), case .toolGroup(let payload) = wg.payload {
            #expect(payload.isExpanded)
        } else {
            Issue.record("Expected auto-opened work group")
        }
        #expect(doc.items.contains { $0.kind == .prose })

        // Explicitly collapsing the work group works and keeps it collapsed as more work arrives.
        doc.toggleExpansionForAccessibility(id: workID)
        if let wg = doc.item(withID: workID), case .toolGroup(let payload) = wg.payload {
            #expect(!payload.isExpanded)
        }
        reducer.apply(.message(markdown: "Next step."), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        if let wg = doc.item(withID: workID), case .toolGroup(let payload) = wg.payload {
            #expect(!payload.isExpanded)
            #expect(payload.noteCount == 2)
        }

        // Expanding an inner pure tool group before a note turns it into a work group also auto-opens.
        doc.setItems([], pinToBottom: false)
        reducer.apply(.turnStarted(prompt: "Again", isSide: false, runID: "r2"), reveal: false)
        reducer.apply(.toolSummary(callID: "a1", parentCallID: "", name: "read_file", detail: "1.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "a2", parentCallID: "", name: "read_file", detail: "2.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        doc.toggleExpansionForAccessibility(id: "tool-group-call-a1")
        #expect(doc.indexOfItem(id: "call-a1") != nil)

        reducer.apply(.message(markdown: "Checking one more file."), reveal: false)
        reducer.apply(.toolSummary(callID: "a3", parentCallID: "", name: "read_file", detail: "3.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        #expect(doc.indexOfItem(id: "call-a1") != nil)
        // The expanded work group shows the inner group's rows directly, without its header.
        #expect(doc.items.first { $0.id == "call-a1" }?.depth == 1)
        #expect(doc.indexOfItem(id: "tool-group-call-a1") == nil)
    }

    @Test func collapsedWorkGroupKeepsTrailingRunningToolOfExpandedInnerGroupAtTopLevel() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Checking."),
            Self.tool("t1"),
            Self.tool("t2"),
            Self.tool("t3", running: true),
            Self.prose("turn-1-md-b-0", "Answer."),
        ]
        let collapsedOuter = Self.project(
            raw,
            expandedGroupIDs: ["tool-group-call-t1"])
        #expect(collapsedOuter.items.map(\.id) == [
            "turn-1-prompt", "work-group-narration-turn-1-md-a", "call-t3", "turn-1-md-b-0",
        ])
        #expect(collapsedOuter.items[2].depth == 0)

        // Single-run work group flattens the redundant inner tool group directly to depth 1.
        let expandedOuter = Self.project(
            raw,
            expandedGroupIDs: ["work-group-narration-turn-1-md-a", "tool-group-call-t1"])
        #expect(expandedOuter.items.map(\.id) == [
            "turn-1-prompt", "work-group-narration-turn-1-md-a", "narration-turn-1-md-a",
            "call-t1", "call-t2", "call-t3", "turn-1-md-b-0",
        ])
        #expect(expandedOuter.items[2...5].allSatisfy { $0.depth == 1 })

        // A multi-run work group flattens its inner tool group too, with the trailing running
        // tool beside the flattened calls.
        let multiRunRaw: [PCodeTranscriptItem] = [
            Self.prompt("2"),
            Self.tool("t0"),
            Self.prose("turn-2-md-a-0", "Checking."),
            Self.tool("t1"),
            Self.tool("t2"),
            Self.tool("t3", running: true),
            Self.prose("turn-2-md-b-0", "Answer."),
        ]
        let expandedMulti = Self.project(
            multiRunRaw,
            expandedGroupIDs: ["work-group-call-t0", "tool-group-call-t1"])
        #expect(expandedMulti.items.map(\.id) == [
            "turn-2-prompt", "work-group-call-t0", "call-t0", "narration-turn-2-md-a",
            "call-t1", "call-t2", "call-t3", "turn-2-md-b-0",
        ])
        #expect(expandedMulti.items[2...6].allSatisfy { $0.depth == 1 })
    }

    @Test func expandedWorkGroupFlattensInnerToolGroupsWhetherOrNotTheyWereExpanded() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Checking."),
            Self.tool("t1"),
            Self.tool("t2"),
            Self.prose("turn-1-md-b-0", "Then this."),
            Self.tool("t3"),
            Self.prose("turn-1-md-c-0", "Answer."),
        ]
        let workID = "work-group-narration-turn-1-md-a"
        let collapsedOuter = Self.project(raw)
        #expect(collapsedOuter.items.map(\.id) == ["turn-1-prompt", workID, "turn-1-md-c-0"])

        for inner in [Set<String>(), ["tool-group-call-t1"]] {
            let expanded = Self.project(raw, expandedGroupIDs: inner.union([workID]))
            #expect(expanded.items.map(\.id) == [
                "turn-1-prompt", workID, "narration-turn-1-md-a", "call-t1", "call-t2",
                "narration-turn-1-md-b", "call-t3", "turn-1-md-c-0",
            ])
            #expect(expanded.items[2...6].allSatisfy { $0.depth == 1 })
            #expect(expanded.groupIDByRawItemID["call-t1"] == workID)
            #expect(expanded.groupIDByRawItemID["call-t2"] == workID)
        }
    }

    @Test func steeringBoundaryAndPureToolRunsRespectWorkGroupBoundaries() {
        // Steering prompt + its reply break work stretches cleanly.
        let steered: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Step 1."),
            Self.tool("t1"),
            Self.steering("s1"),
            Self.prose("turn-1-md-b-0", "Direct reply to steering."),
            Self.tool("t2"),
            Self.prose("turn-1-md-c-0", "Step 2."),
            Self.tool("t3"),
            Self.prose("turn-1-md-d-0", "Done."),
        ]
        let projected = Self.project(steered)
        #expect(projected.items.map(\.id) == [
            "turn-1-prompt",
            "work-group-narration-turn-1-md-a",
            "turn-1-steer-s1",
            "turn-1-md-b-0",
            "work-group-call-t2",
            "turn-1-md-d-0",
        ])

        // Pure tool run with 0 notes stays a normal 1-level tool group (isWorkGroup == false).
        let pureTools: [PCodeTranscriptItem] = [
            Self.prompt("2"),
            Self.tool("p1"),
            Self.tool("p2"),
            Self.prose("turn-2-md-a-0", "Done."),
        ]
        let pure = Self.project(pureTools)
        #expect(pure.items.map(\.id) == ["turn-2-prompt", "tool-group-call-p1", "turn-2-md-a-0"])
        if case .toolGroup(let payload) = pure.items[1].payload {
            #expect(!payload.isWorkGroup)
            #expect(payload.noteCount == 0)
        } else {
            Issue.record("Expected pure tool group")
        }

        // A lone note followed only by a running tool stays as a `.narration` row.
        let loneNoteBeforeRunning: [PCodeTranscriptItem] = [
            Self.prompt("3"),
            Self.prose("turn-3-md-a-0", "Starting..."),
            Self.tool("r1", running: true),
        ]
        let ungroupedNote = Self.project(loneNoteBeforeRunning)
        #expect(ungroupedNote.items.map(\.kind) == [.prompt, .narration, .tool])

        // Settled sub-agent and settled non-delegate nested parent (`run_workflow`) break a stretch into two.
        let withNestedParents: [PCodeTranscriptItem] = [
            Self.prompt("4"),
            Self.prose("turn-4-md-a-0", "Before delegate."),
            Self.tool("a1"),
            Self.tool("d1", "delegate_task"),
            Self.tool("dc1", depth: 1),
            Self.prose("turn-4-md-b-0", "Between parents."),
            Self.tool("a2"),
            Self.tool("wf1", "run_workflow"),
            Self.tool("wfc1", depth: 1),
            Self.prose("turn-4-md-c-0", "After workflow."),
            Self.tool("a3"),
            Self.prose("turn-4-md-d-0", "Done."),
        ]
        let splitByParents = Self.project(withNestedParents)
        #expect(splitByParents.items.map(\.id) == [
            "turn-4-prompt",
            "work-group-narration-turn-4-md-a",
            "call-d1",
            "work-group-narration-turn-4-md-b",
            "call-wf1",
            "tool-group-call-wfc1",
            "work-group-narration-turn-4-md-c",
            "turn-4-md-d-0",
        ])
    }

    @Test func expandedInnerToolGroupWithHeldOpenChildNeverDuplicatesInWorkGroup() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("turn-1-md-a-0", "Step 1."),
            Self.tool("t1"),
            Self.tool("t2"),
            Self.tool("t3"),
            Self.prose("turn-1-md-b-0", "Done."),
        ]
        // Collapsed outer work group + expanded inner tool group + `call-t2` held open:
        // `call-t2` and trailing `call-t3` stay outside at depth 0 and are NOT counted in workGroup.entries.
        let collapsedOuter = Self.project(
            raw,
            expandedGroupIDs: ["tool-group-call-t1"],
            heldOpenIDs: ["call-t2"])
        #expect(collapsedOuter.items.map(\.id) == [
            "turn-1-prompt", "work-group-narration-turn-1-md-a", "call-t2", "call-t3", "turn-1-md-b-0",
        ])
        if case .toolGroup(let wg) = collapsedOuter.items[1].payload {
            #expect(wg.entries.map(\.id) == ["call-t1"])
            #expect(wg.totalCount == 1)
            #expect(wg.plainSummaryText == "1 read · 1 note")
        } else {
            Issue.record("Expected work group")
        }
        #expect(collapsedOuter.groupIDByRawItemID["call-t2"] == nil)
        #expect(collapsedOuter.groupIDByRawItemID["call-t3"] == nil)
        #expect(collapsedOuter.items[2].depth == 0)
        #expect(collapsedOuter.items[3].depth == 0)

        // Expanded outer work group + expanded inner tool group: all children stay mounted,
        // flattened to depth 1 under the work group.
        let expandedOuter = Self.project(
            raw,
            expandedGroupIDs: ["work-group-narration-turn-1-md-a", "tool-group-call-t1"],
            heldOpenIDs: ["call-t2"])
        #expect(expandedOuter.items.map(\.id) == [
            "turn-1-prompt", "work-group-narration-turn-1-md-a", "narration-turn-1-md-a",
            "call-t1", "call-t2", "call-t3", "turn-1-md-b-0",
        ])
        #expect(expandedOuter.items[3...5].allSatisfy { $0.depth == 1 })

        // A multi-run work group flattens its expanded inner tool group the same way.
        let multiRunRaw: [PCodeTranscriptItem] = [
            Self.prompt("2"),
            Self.tool("t0"),
            Self.prose("turn-2-md-a-0", "Step 1."),
            Self.tool("t1"),
            Self.tool("t2"),
            Self.tool("t3"),
            Self.prose("turn-2-md-b-0", "Done."),
        ]
        let expandedMulti = Self.project(
            multiRunRaw,
            expandedGroupIDs: ["work-group-call-t0", "tool-group-call-t1"],
            heldOpenIDs: ["call-t2"])
        #expect(expandedMulti.items.map(\.id) == [
            "turn-2-prompt", "work-group-call-t0", "call-t0", "narration-turn-2-md-a",
            "call-t1", "call-t2", "call-t3", "turn-2-md-b-0",
        ])
        #expect(expandedMulti.items[2...6].allSatisfy { $0.depth == 1 })
    }

    @Test @MainActor func collapsedWorkGroupHoldsTrailingToolEvenWhenInnerToolGroupWasExpanded() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.5
        doc.cardHolds.foldQuietSeconds = 2
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "0.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Checking files."), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)

        // Expand the multi-run work group (its inner group flattens, so no `tool-group-call-t1`
        // header to open), then collapse it again.
        doc.toggleExpansionForAccessibility(id: "work-group-call-t0")
        #expect(doc.indexOfItem(id: "tool-group-call-t1") == nil)
        #expect(doc.items.first { $0.id == "call-t1" }?.depth == 1)
        doc.toggleExpansionForAccessibility(id: "work-group-call-t0")
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])

        // A trailing tool settling live while the outer work group is collapsed stays held open at depth 0.
        reducer.apply(.toolStarted(callID: "t3", parentCallID: "", name: "read_file", detail: "c.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "read_file", detail: "c.swift", command: "", failed: false, elapsedSeconds: 0.05, error: "", result: "ok", isBackgroundJob: false), reveal: true)
        #expect(doc.indexOfItem(id: "call-t3") != nil)
        #expect(doc.items.last?.depth == 0)

        // When `t3` eventually flushes into the collapsed work group, absorbPulse and revision bump.
        let prevRev = doc.item(withID: "work-group-call-t0")?.revision ?? 0
        doc.flushHeldOpenToolFolds()
        #expect(doc.indexOfItem(id: "call-t3") == nil)
        if let wg = doc.item(withID: "work-group-call-t0"), case .toolGroup(let payload) = wg.payload {
            #expect(payload.totalCount == 4)
            #expect(payload.absorbPulse > 0)
            #expect(wg.revision > prevRev)
        } else {
            Issue.record("Expected updated work group after fold")
        }
    }

    @Test @MainActor func expandingWorkGroupDoesNotHideHeldOpenCardIntoCollapsedInnerToolGroup() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.5
        doc.cardHolds.foldQuietSeconds = 2
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "0.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Checking."), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.05, error: "", result: "line 1\nline 2", isBackgroundJob: false), reveal: true)
        doc.toggleExpansionForAccessibility(id: "call-t2")
        #expect(doc.indexOfItem(id: "call-t2") != nil)

        // Expanding the multi-run work group above `call-t2` keeps the held/in-use card visible and
        // moves it straight into the flattened work group at depth 1, not left outside at depth 0.
        doc.toggleExpansionForAccessibility(id: "work-group-call-t0")
        #expect(doc.indexOfItem(id: "call-t2") != nil)
        #expect(doc.isItemExpanded(id: "call-t2"))
        #expect(doc.items.first { $0.id == "call-t2" }?.depth == 1)
        #expect(doc.indexOfItem(id: "tool-group-call-t1") == nil)
        #expect(doc.items.filter { $0.id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) }.count == 1)
    }

    @Test @MainActor func hiddenExpandedRawToolInsideCollapsedInnerGroupDoesNotAutoOpenNewWorkGroup() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "a1", parentCallID: "", name: "read_file", detail: "1.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "line 1", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "a2", parentCallID: "", name: "read_file", detail: "2.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        doc.toggleExpansionForAccessibility(id: "tool-group-call-a1")
        doc.toggleExpansionForAccessibility(id: "call-a1")
        doc.toggleExpansionForAccessibility(id: "tool-group-call-a1")
        #expect(doc.indexOfItem(id: "call-a1") == nil)

        reducer.apply(.message(markdown: "Note after collapsed group."), reveal: false)
        reducer.apply(.toolSummary(callID: "a3", parentCallID: "", name: "read_file", detail: "3.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        if let wg = doc.item(withID: "work-group-call-a1"), case .toolGroup(let payload) = wg.payload {
            #expect(!payload.isExpanded)
        } else {
            Issue.record("Expected collapsed work group when raw tool was hidden inside collapsed inner group")
        }
    }

    @Test @MainActor func scrolledUpOnNoteLedWorkGroupAnchorsToNoteTopWhenTurningDemoteNotesOff() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 680, height: 320)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        for n in 0..<8 {
            reducer.apply(.turnStarted(prompt: "Old \(n)", isSide: false, runID: "old-\(n)"), reveal: false)
            reducer.apply(.message(markdown: "Old answer \(n)."), reveal: false)
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }
        reducer.apply(.turnStarted(prompt: "Target", isSide: false, runID: "r1"), reveal: false)
        let longNote = Array(repeating: "Target opening prose line.", count: 14).joined(separator: "\n\n")
        reducer.apply(.message(markdown: longNote), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Final answer."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()

        let workIdx = try #require(doc.items.firstIndex { $0.id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) })
        let workY = doc.layoutEngine.entries[workIdx].yOffset
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: workY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)

        doc.demoteNotes = false
        doc.layoutSubtreeIfNeeded()
        let firstNoteProseIdx = try #require(doc.items.firstIndex { $0.plainText.contains("Target opening prose line.") })
        let noteScreenY = doc.layoutEngine.entries[firstNoteProseIdx].yOffset - scrollView.contentView.bounds.origin.y
        #expect(abs(noteScreenY) < 20)
    }

    @Test @MainActor func workGroupDividerCopyAndFindContracts() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "NoteStartedFirst."), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Answer."), reveal: false)

        // Divider targets work-group whose first raw item is a demoted narration prose row.
        doc.showNewDivider(after: PCodeNewDivider.Position(prompts: 1, complete: false), scroll: false)
        let divider = try #require(doc.subviews.compactMap { $0 as? PCodeNewDividerView }.first)
        #expect(!divider.isHidden)
        #expect(divider.frame.midY <= doc.layoutEngine.entries[1].yOffset + 0.5)

        // Collapsed copy / Find exposes the summary line (matching pure collapsed tool groups).
        doc.selectAll(nil)
        let collapsedCopy = doc.selectedPlainText()
        #expect(collapsedCopy.contains("1 read · 1 note"))
        #expect(!collapsedCopy.contains("NoteStartedFirst."))
        let collapsedSearch = doc.currentSearchIndex()
        #expect(collapsedSearch.entries.count == doc.items.count)

        // Expanded work group exposes level-1 step rows in Find/Copy.
        doc.toggleExpansionForAccessibility(id: "work-group-narration-host-msg-1")
        doc.selectAll(nil)
        let expandedCopy = doc.selectedPlainText()
        #expect(expandedCopy.contains("NoteStartedFirst."))
    }

    @Test @MainActor func thinkingVisiblePreservesAutoExpandedWorkGroupAcrossThinkingSeparators() {
        let thinking = PCodeTranscriptItem(
            id: "think-1",
            payload: .thinking(PCodeThinkingPayload(text: "Reasoning step.")),
            spacingAfter: 6)
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.prose("msg1-b0", "Checking files first."),
            Self.tool("r1", "read_file"),
            thinking,
            Self.prose("msg2-b0", "Applying the fix now."),
            Self.tool("e1", "edit_file"),
            PCodeTranscriptItem(
                id: "think-2",
                payload: .thinking(PCodeThinkingPayload(text: "Double checking.")),
                spacingAfter: 6),
            Self.prose("msg3-b0", "Verifying after edit."),
            Self.tool("r2", "read_file"),
            Self.prose("ans-b0", "All done."),
        ]

        let expansion = PCodeGroupExpansion(automatic: [.edits])
        let shown = PCodeToolGrouper.project(
            rawItems: raw,
            groupTools: true,
            hideThinking: false,
            expandedGroupIDs: [],
            absorbPulses: [:],
            demoteNotes: true,
            expansion: expansion)

        // All three sub-work-groups around `.thinking` inherit stretch-level auto-expand from `e1`,
        // so none of the interim notes get hidden when Thinking is on.
        let workGroups = shown.items.compactMap { item -> (String, PCodeToolGroupPayload)? in
            if case .toolGroup(let payload) = item.payload, payload.isWorkGroup {
                return (item.id, payload)
            }
            return nil
        }
        #expect(workGroups.count == 3)
        #expect(workGroups.allSatisfy { $0.1.isExpanded })
        let shownExcerpts = shown.items.compactMap { item -> String? in
            if case .narration(let note) = item.payload { return note.excerpt }
            return nil
        }
        #expect(shownExcerpts == ["Checking files first.", "Applying the fix now.", "Verifying after edit."])

        // Explicit per-group collapse still overrides stretch-level auto-expand.
        let collapsedFirst = PCodeToolGrouper.project(
            rawItems: raw,
            groupTools: true,
            hideThinking: false,
            expandedGroupIDs: [],
            absorbPulses: [:],
            demoteNotes: true,
            expansion: PCodeGroupExpansion(automatic: [.edits], collapsed: [workGroups[0].0]))
        let firstAfterCollapse = collapsedFirst.items.first { $0.id == workGroups[0].0 }
        if case .toolGroup(let payload) = firstAfterCollapse?.payload {
            #expect(!payload.isExpanded)
        } else {
            Issue.record("Expected collapsed first work group")
        }
        let thirdAfterCollapse = collapsedFirst.items.first { $0.id == workGroups[2].0 }
        if case .toolGroup(let payload) = thirdAfterCollapse?.payload {
            #expect(payload.isExpanded)
        } else {
            Issue.record("Expected expanded third work group")
        }

        // With Thinking off (`hideThinking: true`), hidden `.thinking` rows are still stripped so
        // consecutive reads separated by hidden thinking group into a single tool group.
        let readsOnly: [PCodeTranscriptItem] = [
            Self.prompt("2"),
            Self.tool("r10", "read_file"),
            thinking,
            Self.tool("r11", "read_file"),
            Self.prose("ans2-b0", "Done."),
        ]
        let hidden = PCodeToolGrouper.project(
            rawItems: readsOnly,
            groupTools: true,
            hideThinking: true,
            expandedGroupIDs: [],
            absorbPulses: [:],
            demoteNotes: true)
        #expect(hidden.items.contains { $0.id == "tool-group-call-r10" })
        #expect(!hidden.items.contains { $0.kind == .thinking })
    }

    @Test @MainActor func togglingShowThinkingOnPreservesPreviouslyVisibleNotesAndHonorsExplicitCollapse() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = []
        doc.setShowThinking(false, animate: false)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect repo", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "First interim note."), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift",
                command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                isBackgroundJob: false),
            reveal: false)
        reducer.apply(.thinking(text: "Thinking between reads.", elapsedSeconds: 0.3), reveal: false)
        reducer.apply(.message(markdown: "Second interim note."), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift",
                command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                isBackgroundJob: false),
            reveal: false)
        reducer.apply(.message(markdown: "Final answer."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()

        // With Thinking off, both notes fold into one work group; manually expand it.
        let singleWorkID = try #require(doc.items.first { $0.id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) }?.id)
        doc.toggleExpansionForAccessibility(id: singleWorkID)
        let excerptsOff = doc.items.compactMap { item -> String? in
            if case .narration(let note) = item.payload { return note.excerpt }
            return nil
        }
        #expect(excerptsOff == ["First interim note.", "Second interim note."])

        // Turning Thinking on splits the stretch at the thinking row; both sub-work-groups must
        // stay open so neither interim note disappears.
        doc.setShowThinking(true, animate: false)
        let splitWorkIDs = doc.items.compactMap { item -> String? in
            if case .toolGroup(let payload) = item.payload, payload.isWorkGroup { return item.id }
            return nil
        }
        #expect(splitWorkIDs.count == 2)
        let excerptsOn = doc.items.compactMap { item -> String? in
            if case .narration(let note) = item.payload { return note.excerpt }
            return nil
        }
        #expect(excerptsOn == ["First interim note.", "Second interim note."])

        // Explicitly collapsing the second sub-group is honored even across subsequent toggles.
        let secondWorkID = splitWorkIDs[1]
        doc.toggleExpansionForAccessibility(id: secondWorkID)
        doc.setShowThinking(false, animate: false)
        doc.setShowThinking(true, animate: false)
        let secondAfterRetoggle = try #require(doc.items.first { $0.id == secondWorkID })
        if case .toolGroup(let payload) = secondAfterRetoggle.payload {
            #expect(!payload.isExpanded)
        } else {
            Issue.record("Expected second split work group")
        }
    }

    @Test @MainActor func thinkingOnExpandsAndCollapsesSplitWorkGroupsIndependently() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = []
        doc.setShowThinking(true, animate: false)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect repo", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "First interim note."), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift",
                command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                isBackgroundJob: false),
            reveal: false)
        reducer.apply(.thinking(text: "Thinking between reads.", elapsedSeconds: 0.3), reveal: false)
        reducer.apply(.message(markdown: "Second interim note."), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift",
                command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                isBackgroundJob: false),
            reveal: false)
        reducer.apply(.message(markdown: "Final answer."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()

        func workGroupStates() -> [(id: String, isExpanded: Bool)] {
            doc.items.compactMap { item in
                if case .toolGroup(let payload) = item.payload, payload.isWorkGroup {
                    return (item.id, payload.isExpanded)
                }
                return nil
            }
        }

        let initial = workGroupStates()
        #expect(initial.count == 2)
        #expect(!initial[0].isExpanded && !initial[1].isExpanded)

        // Expanding the first group must NOT expand the second group across `.thinking`.
        doc.toggleExpansionForAccessibility(id: initial[0].id)
        let afterFirstExpand = workGroupStates()
        #expect(afterFirstExpand.count == 2)
        #expect(afterFirstExpand[0].isExpanded)
        #expect(!afterFirstExpand[1].isExpanded)

        // Expand the second group independently, then collapse the first: the second must stay open.
        doc.toggleExpansionForAccessibility(id: initial[1].id)
        let afterBothExpanded = workGroupStates()
        #expect(afterBothExpanded[0].isExpanded && afterBothExpanded[1].isExpanded)

        doc.toggleExpansionForAccessibility(id: initial[0].id)
        let afterFirstCollapse = workGroupStates()
        #expect(!afterFirstCollapse[0].isExpanded)
        #expect(afterFirstCollapse[1].isExpanded)
    }

    @Test @MainActor func sectionedStretchAcrossThinkingPreservesVisibilityOnToggleAndCollapsesIndependently() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = []
        doc.setShowThinking(false, animate: false)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func emitHalf(prefix: String, note: String) {
            reducer.apply(.message(markdown: note), reveal: false)
            reducer.apply(
                .toolSummary(
                    callID: "\(prefix)-j1", parentCallID: "", name: "shell", detail: "make \(prefix)1",
                    command: "make \(prefix)1", failed: false, elapsedSeconds: 1.0, error: "", result: "done",
                    isBackgroundJob: true),
                reveal: false)
            reducer.apply(
                .toolSummary(
                    callID: "\(prefix)-r1", parentCallID: "", name: "read_file", detail: "\(prefix)1.swift",
                    command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                    isBackgroundJob: false),
                reveal: false)
            reducer.apply(
                .toolSummary(
                    callID: "\(prefix)-j2", parentCallID: "", name: "shell", detail: "make \(prefix)2",
                    command: "make \(prefix)2", failed: false, elapsedSeconds: 1.0, error: "", result: "done",
                    isBackgroundJob: true),
                reveal: false)
            reducer.apply(
                .toolSummary(
                    callID: "\(prefix)-e1", parentCallID: "", name: "edit_file", detail: "\(prefix).swift",
                    command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "edited",
                    isBackgroundJob: false),
                reveal: false)
            reducer.apply(
                .toolSummary(
                    callID: "\(prefix)-j3", parentCallID: "", name: "shell", detail: "make \(prefix)3",
                    command: "make \(prefix)3", failed: false, elapsedSeconds: 1.0, error: "", result: "done",
                    isBackgroundJob: true),
                reveal: false)
            reducer.apply(
                .toolSummary(
                    callID: "\(prefix)-j4", parentCallID: "", name: "shell", detail: "make \(prefix)4",
                    command: "make \(prefix)4", failed: false, elapsedSeconds: 1.0, error: "", result: "done",
                    isBackgroundJob: true),
                reveal: false)
        }

        reducer.apply(.turnStarted(prompt: "Build and fix", isSide: false, runID: "r-sec"), reveal: false)
        emitHalf(prefix: "a", note: "First half note.")
        reducer.apply(.thinking(text: "Pausing between phases.", elapsedSeconds: 0.4), reveal: false)
        emitHalf(prefix: "b", note: "Second half note.")
        reducer.apply(.message(markdown: "All finished."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()

        func sections(where predicate: (PCodeToolGroupPayload) -> Bool) -> [(id: String, isExpanded: Bool)] {
            doc.items.compactMap { item in
                if case .toolGroup(let payload) = item.payload, predicate(payload) {
                    return (item.id, payload.isExpanded)
                }
                return nil
            }
        }

        // With Thinking off, the whole stretch is one command section, one edit section, and one digest.
        let initialCommands = sections { $0.isCommandSection }
        let initialEdits = sections { $0.isEditSection }
        let initialDigests = sections { $0.isDigest }
        #expect(initialCommands.count == 1)
        #expect(initialEdits.count == 1)
        #expect(initialDigests.count == 1)

        // Manually expand all three before turning Thinking on.
        doc.toggleExpansionForAccessibility(id: initialCommands[0].id)
        doc.toggleExpansionForAccessibility(id: initialEdits[0].id)
        doc.toggleExpansionForAccessibility(id: initialDigests[0].id)

        // Turning Thinking on splits each section across `.thinking`; every newly split section
        // must inherit open state under its own ID so nothing disappears.
        doc.setShowThinking(true, animate: false)
        let splitCommands = sections { $0.isCommandSection }
        let splitEdits = sections { $0.isEditSection }
        let splitDigests = sections { $0.isDigest }
        #expect(splitCommands.count == 2)
        #expect(splitEdits.count == 2)
        #expect(splitDigests.count == 2)
        #expect(splitCommands.allSatisfy { $0.isExpanded })
        #expect(splitEdits.allSatisfy { $0.isExpanded })
        #expect(splitDigests.allSatisfy { $0.isExpanded })
        let excerptsOn = doc.items.compactMap { item -> String? in
            if case .narration(let note) = item.payload { return note.excerpt }
            return nil
        }
        #expect(excerptsOn == ["First half note.", "Second half note."])
        let visibleIDs = Set(doc.items.map(\.id))
        for expectedID in ["call-a-r1", "call-b-r1", "call-a-e1", "call-b-e1", "call-a-j1", "call-b-j1"] {
            #expect(visibleIDs.contains(expectedID))
        }

        // Collapsing each leading section must NOT collapse the corresponding trailing section.
        doc.toggleExpansionForAccessibility(id: splitCommands[0].id)
        doc.toggleExpansionForAccessibility(id: splitEdits[0].id)
        doc.toggleExpansionForAccessibility(id: splitDigests[0].id)
        let commandsAfterFirstCollapse = sections { $0.isCommandSection }
        let editsAfterFirstCollapse = sections { $0.isEditSection }
        let digestsAfterFirstCollapse = sections { $0.isDigest }
        #expect(!commandsAfterFirstCollapse[0].isExpanded && commandsAfterFirstCollapse[1].isExpanded)
        #expect(!editsAfterFirstCollapse[0].isExpanded && editsAfterFirstCollapse[1].isExpanded)
        #expect(!digestsAfterFirstCollapse[0].isExpanded && digestsAfterFirstCollapse[1].isExpanded)

        // Collapsing the trailing digest persists across a Thinking off -> on round-trip.
        doc.toggleExpansionForAccessibility(id: splitDigests[1].id)
        doc.setShowThinking(false, animate: false)
        doc.setShowThinking(true, animate: false)
        let digestsAfterRetoggle = sections { $0.isDigest }
        #expect(digestsAfterRetoggle.count == 2)
        #expect(!digestsAfterRetoggle[1].isExpanded)
    }
}
