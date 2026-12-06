import AppKit
import Foundation
import Testing
@testable import Ghostty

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
        expandedNoteIDs: Set<String> = []
    ) -> PCodeToolGrouper.Projection {
        PCodeToolGrouper.project(
            rawItems: raw,
            groupTools: groupTools,
            expandedGroupIDs: expandedGroupIDs,
            absorbPulses: [:],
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

        // With tool grouping on, the note still separates runs instead of joining a pill.
        let grouped = Self.project(raw)
        #expect(grouped.items.map(\.kind) == [.prompt, .narration, .tool, .prose, .prompt, .prose])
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

        let collapsed = Self.project(raw)
        #expect(collapsed.items.map(\.kind) == [.prompt, .narration, .tool, .prose])
        let note = Self.narration(collapsed.items[1])
        #expect(note?.excerpt == "Plan:")
        #expect(note?.markdown == full)
        #expect(note?.hasMore == true)
        #expect(Set(collapsed.narrationIDByRawItemID.keys) == Set(rows.map(\.id)))

        let expanded = Self.project(raw, expandedNoteIDs: ["narration-turn-1-md-a"])
        #expect(expanded.items.map(\.id) == [
            "turn-1-prompt", "narration-turn-1-md-a", "turn-1-md-a-0", "turn-1-md-a-1", "turn-1-md-a-2", "call-t1", "turn-1-md-b-0",
        ])
        #expect(Self.narration(expanded.items[1])?.isExpanded == true)
        #expect(expanded.items[2...4].map(\.kind) == [.prose, .codeBlock, .table])

        // A message opening with code or a table shows a one-line stand-in.
        let codeFirst = Self.project([Self.prompt("2"), rows[1], Self.tool("t2"), Self.prose("turn-2-md-z-0", "ok")])
        #expect(Self.narration(codeFirst.items[1])?.excerpt == "swift: `let x = 1`")
        let tableFirst = Self.project([Self.prompt("3"), rows[2], Self.tool("t3"), Self.prose("turn-3-md-z-0", "ok")])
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

    @Test func transcriptPreferencesDefaultsToDemotedNotesAndPersists() {
        let suite = "PCodeQuietTranscriptTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            Issue.record("Could not create a UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = PCodeTranscriptPreferences(defaults: defaults)
        #expect(prefs.demoteNotes)
        prefs.demoteNotes = false
        #expect(PCodeTranscriptPreferences(defaults: defaults).demoteNotes == false)
    }

    @Test @MainActor func noteTurnsIntermediaryLiveAndKeepsExpandStateAcrossUpdates() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.groupTools = true
        doc.demoteNotes = true
        doc.minimumLiveCardSeconds = 0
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

    @Test func settledDelegateFoldsIntoRunPillAndExpandsWithChildrenInOrder() {
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.tool("t1"),
            Self.tool("d1", "delegate_task"),
            Self.tool("c1", depth: 1),
            Self.tool("c2", "shell", depth: 1, failed: true),
            Self.tool("t2"),
            Self.tool("d2", "delegate_task"),
            Self.tool("t3"),
        ]
        let collapsed = Self.project(raw, demoteNotes: false)
        #expect(collapsed.items.map(\.kind) == [.prompt, .toolGroup])
        let groupID = "tool-group-call-t1"
        #expect(collapsed.items[1].id == groupID)
        guard case .toolGroup(let payload) = collapsed.items[1].payload else { return }
        #expect(payload.entries.map(\.id) == ["call-t1", "call-d1", "call-t2", "call-d2", "call-t3"])
        #expect(PCodeToolGroupCardView.isQuiet(payload))
        #expect(payload.plainSummaryText == "5 tools · 3 reads · 2 sub-agents")
        // Partial-failure quiet pills keep the outline checkmark rather than a filled badge.
        let mixedPayload = PCodeToolGroupPayload(
            entries: [
                PCodeToolGroupEntry(id: "a", content: .tool(Self.call(1, "edit_file")), depth: 0),
                PCodeToolGroupEntry(id: "b", content: .tool(Self.call(2, "shell", failed: true)), depth: 0),
            ],
            isExpanded: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        #expect(PCodeToolGroupCardView.iconSpec(for: mixedPayload, theme: theme).symbol == "checkmark.circle")
        // Nested calls ride along with their sub-agent, so revealing one opens the pill first.
        #expect(collapsed.groupIDByRawItemID["call-c1"] == groupID)
        #expect(collapsed.groupIDByRawItemID["call-c2"] == groupID)

        let expanded = Self.project(raw, demoteNotes: false, expandedGroupIDs: [groupID])
        #expect(expanded.items.map(\.id) == [
            "turn-1-prompt", groupID, "call-t1", "call-d1", "tool-group-call-c1", "call-t2", "call-d2", "call-t3",
        ])
        #expect(expanded.items.map(\.depth) == [0, 0, 1, 1, 2, 1, 1, 1])
        guard case .toolGroup(let nested) = expanded.items[4].payload else { return }
        #expect(nested.isNestedGroup)
        #expect(nested.entries.map(\.id) == ["call-c1", "call-c2"])
        #expect(nested.failedCount == 1)

        let both = Self.project(raw, demoteNotes: false, expandedGroupIDs: [groupID, "tool-group-call-c1"])
        #expect(both.items.map(\.id) == [
            "turn-1-prompt", groupID, "call-t1", "call-d1", "tool-group-call-c1", "call-c1", "call-c2",
            "call-t2", "call-d2", "call-t3",
        ])
        #expect(both.items[5].depth == 3)
        #expect(both.items[6].depth == 3)
    }

    @Test func runningDelegateOrRunningChildStaysVisible() {
        var raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.tool("t1"),
            Self.tool("t0"),
            Self.tool("d1", "delegate_task", running: true),
            Self.tool("c1", depth: 1),
            Self.tool("t2"),
            Self.tool("t3"),
        ]
        let running = Self.project(raw, demoteNotes: false)
        #expect(running.items.map(\.id) == [
            "turn-1-prompt", "tool-group-call-t1", "call-d1", "tool-group-call-c1", "tool-group-call-t2",
        ])

        // The delegate finished but a nested call is still running: still its own row.
        raw[3] = Self.tool("d1", "delegate_task")
        raw[4] = Self.tool("c1", depth: 1, running: true)
        let childRunning = Self.project(raw, demoteNotes: false)
        #expect(childRunning.items.map(\.id) == running.items.map(\.id))

        // A lone finished delegate keeps its own row and nested window, as before.
        let lone = Self.project([Self.prompt("2"), Self.tool("d9", "delegate_task"), Self.tool("c9", depth: 1)], demoteNotes: false)
        #expect(lone.items.map(\.id) == ["turn-2-prompt", "call-d9", "tool-group-call-c9"])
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

    @Test func foldedParentPreservesLastChildTurnEndSpacingAndSkipsNonToolChildren() {
        let lastChild = PCodeTranscriptItem(
            id: "call-c2",
            payload: .tool(Self.call(22, "read_file"), isExpanded: false),
            spacingAfter: 28,
            depth: 1)
        let raw: [PCodeTranscriptItem] = [
            Self.prompt("1"),
            Self.tool("t1"),
            Self.tool("d1", "delegate_task"),
            Self.tool("c1", depth: 1),
            lastChild,
        ]
        let collapsed = Self.project(raw, demoteNotes: false)
        #expect(collapsed.items.map(\.kind) == [.prompt, .toolGroup])
        #expect(collapsed.items[1].spacingAfter == 28)

        let expanded = Self.project(raw, demoteNotes: false, expandedGroupIDs: ["tool-group-call-t1"])
        #expect(expanded.items.last?.spacingAfter == 28)

        // A parent with a non-tool nested child stays its own row instead of hiding or duplicating it.
        let nonToolChild = PCodeTranscriptItem(id: "note-child", payload: .note(text: "Sub-agent note", tone: .info), spacingAfter: 6, depth: 1)
        let withNote: [PCodeTranscriptItem] = [
            Self.prompt("2"),
            Self.tool("t1"),
            Self.tool("d1", "delegate_task"),
            Self.tool("c1", depth: 1),
            nonToolChild,
            Self.tool("t2"),
        ]
        let proj = Self.project(withNote, demoteNotes: false, expandedGroupIDs: ["tool-group-call-c1"])
        #expect(proj.items.filter { $0.id == "note-child" }.count == 1)
    }
}
