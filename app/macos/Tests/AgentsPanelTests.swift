import AppKit
import Testing
@testable import Pcode

@MainActor
struct AgentsPanelTests {
    private static func agent(
        _ id: Int, status: InspectorAgentItem.Status = .running, question: String? = nil, report: String = "",
        turn: Int = 1
    ) -> InspectorAgentItem {
        InspectorAgentItem(
            id: "w\(id)", workerID: "w\(id)", role: "checking part \(id)", detail: "checking part \(id)",
            activityPhase: "Reading", model: "claude:claude-opus-5-6", status: status,
            startedAt: Date(timeIntervalSinceNow: -10), reportMarkdown: report, pendingQuestion: question,
            createdSequence: id, turnIndex: turn)
    }

    private static func state() -> (AgentsPanelState, ComposerSession) {
        let directory = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: directory, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        return (AgentsPanelState(pane: SessionPane(composer: session, directory: directory, sessionID: "panel")), session)
    }

    @Test func aFinishedAgentKeepsItsLineAsALinkToItsReport() {
        let (state, session) = Self.state()
        defer { session.stop() }
        state.update(agents: [Self.agent(2), Self.agent(1)], turn: 1, isLeadBusy: true)
        #expect(state.panel.rows.map(\.id) == ["w1", "w2"])
        #expect(state.panel.summary == "2 running" && state.panel.shortText == "2 running")
        let done = Self.agent(1, status: .completed, report: "## Summary\n\nAll **fine**.")
        state.update(agents: [done, Self.agent(2)], turn: 1, isLeadBusy: true)
        // The same lines in the same order: nothing moves.
        #expect(state.panel.rows.map(\.id) == ["w1", "w2"])
        #expect(state.panel.rows[0].operation == "All fine." && state.panel.rows[0].state == .done)
        #expect(state.panel.summary == "1 running · 1 done")
        state.update(agents: [done, Self.agent(2, status: .failed)], turn: 1, isLeadBusy: false)
        #expect(state.panel.count == 2 && state.panel.shortText == "1 done · 1 failed")
    }

    @Test func theNextMessageClearsOnlyWhatIsFinished() {
        let (state, session) = Self.state()
        defer { session.stop() }
        state.update(agents: [Self.agent(1), Self.agent(2)], turn: 1, isLeadBusy: true)
        let done = Self.agent(1, status: .completed)
        state.update(agents: [done, Self.agent(2)], turn: 2, isLeadBusy: true)
        #expect(state.panel.rows.map(\.id) == ["w2"])
        // Started before the message, finished after it: its report is still news.
        state.update(agents: [done, Self.agent(2, status: .completed)], turn: 2, isLeadBusy: true)
        #expect(state.panel.rows.map(\.id) == ["w2"])
        state.update(agents: [done, Self.agent(2, status: .completed)], turn: 3, isLeadBusy: true)
        #expect(state.panel.count == 0)
    }

    @Test func stoppedAgentsAreNotCalledDone() {
        let agents = [Self.agent(1, status: .cancelled), Self.agent(2, status: .incomplete), Self.agent(3, status: .completed)]
        let panel = AgentsPanel.build(agents: agents, finished: ["w1", "w2", "w3"], isLeadBusy: false)
        #expect(panel.summary == "1 done · 2 stopped")
        // Nothing to open: the line doesn't promise a report.
        #expect(panel.reportedIDs.isEmpty)
    }

    @Test func aStoredReportPreviewsItsWordsNotWhereItIsStored() {
        let stored = "[Tool output too large (90,000 chars); stored to handle 'a/b.0'. Read it with read_tool_result(handle='a/b.0').]\n"
            + "---\nworker_id: w1\n---\n\nAll fine."
        let panel = AgentsPanel.build(
            agents: [Self.agent(1, status: .completed, report: stored)], finished: ["w1"], isLeadBusy: false)
        #expect(panel.rows.first?.operation == "All fine.")
        #expect(panel.reportedIDs == ["w1"])
    }

    @Test func aShortPaneKeepsItsRoomForTheTranscript() {
        #expect(AgentsPanelPlace(canSwitchAgents: true, paneHeight: 700) == .panel)
        #expect(AgentsPanelPlace(canSwitchAgents: true, paneHeight: 240) == .overview)
        #expect(AgentsPanelPlace(canSwitchAgents: true, paneHeight: 0) == .panel)
        #expect(AgentsPanelPlace(canSwitchAgents: false, paneHeight: 700) == .countOnly)
    }

    /// After a reconnect the history waits for the Inspector, but a new turn must still clear these.
    @Test func aNewTurnReachesThePanelWhileHistoryIsDeferred() {
        let (_, session) = Self.state()
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: FileManager.default.temporaryDirectory.path, sessionID: "panel")
        let turn: [HostEvent] = [
            .turnStarted(prompt: "Go", isSide: false, runID: "a"),
            .toolStarted(callID: "d", parentCallID: "", name: "delegate_task", detail: "x", command: "", purpose: ""),
            .turnEnded(status: .complete),
        ]
        for event in turn { pane.applyInspectorEvent(event) }
        #expect(!pane.agentsStore.agents.isEmpty)
        pane.applyInspectorEvent(.history(turn))
        let before = pane.agentsStore.readerTurnIndex
        pane.applyInspectorEvent(.turnStarted(prompt: "Next", isSide: false, runID: "b"))
        #expect(pane.agentsStore.readerTurnIndex == before + 1)
    }

    @Test func openingAnOldSessionListsNothing() {
        let (state, session) = Self.state()
        defer { session.stop() }
        state.update(agents: [Self.agent(1, status: .completed, turn: 4)], turn: 4, isLeadBusy: false)
        #expect(state.panel.count == 0)
        // Attached mid-turn, one that is already done belongs to the team.
        state.update(agents: [Self.agent(1, status: .completed, turn: 4), Self.agent(2, turn: 4)], turn: 4, isLeadBusy: true)
        #expect(state.panel.rows.map(\.id) == ["w1", "w2"])
    }

    @Test func aQuestionNeverHidesBehindTheCount() {
        var agents = (1...8).map { Self.agent($0) }
        agents[0] = Self.agent(1, status: .completed)
        agents[6] = Self.agent(7, question: "Which one?")
        let panel = AgentsPanel.build(agents: agents, finished: ["w1"], isLeadBusy: true)
        // The question, then what still runs, in the order they were delegated.
        #expect(panel.rows.map(\.id) == ["w2", "w3", "w7"])
        #expect(panel.hiddenCount == 5 && panel.count == 8 && panel.shortText == "1 needs you")
        // Four fit without a line to count one more.
        let four = AgentsPanel.build(agents: Array(agents[1...4]), finished: [], isLeadBusy: true)
        #expect(four.rows.count == 4 && four.hiddenCount == 0)
    }

    @Test func finishedBackgroundWorkIsNotANewMessage() {
        let store = InspectorAgentsStore()
        store.apply(.turnStarted(prompt: "Go", isSide: false, runID: "a"))
        #expect(store.readerTurnIndex == 1)
        store.apply(.turnStarted(prompt: "[j1] done", isSide: false, runID: "b", source: "job"))
        #expect(store.currentTurnIndex == 2 && store.readerTurnIndex == 1)
        store.apply(.turnStarted(prompt: "Next", isSide: false, runID: "c"))
        #expect(store.readerTurnIndex == 3)
    }

    // MARK: In the transcript

    private static func prose(_ id: String, _ text: String) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
    }

    private static func transcript() -> (TranscriptScrollView, TranscriptDocumentView) {
        let scroll = TranscriptScrollView(
            typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 700, height: 420)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.demoteNotes = false
        doc.showThinking = true
        doc.groupTools = true
        doc.setItems((0..<30).map { prose("row-\($0)", "Paragraph \($0) in the transcript.") }, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        return (scroll, doc)
    }

    // MARK: The line where they were delegated

    private static func delegation(_ id: Int, running: Bool, failed: Bool = false, depth: Int = 0) -> TranscriptItem {
        TranscriptItem(id: "call-\(id)", payload: .tool(PeekToolCall(
            id: id, name: "delegate_task", detail: "worker · checking part \(id)", failed: failed,
            elapsedSeconds: running ? nil : 2, command: "", isRunning: running), isExpanded: false), depth: depth)
    }

    private static func project(_ rows: [TranscriptItem], expanded: Set<String> = []) -> ToolGrouper.Projection {
        ToolGrouper.project(rawItems: rows, groupTools: true, expandedGroupIDs: expanded, absorbPulses: [:])
    }

    @Test func agentsDelegatedTogetherAreOneLineThatTicksThemOff() throws {
        let rows = [Self.delegation(1, running: true), Self.delegation(2, running: false), Self.delegation(3, running: false, failed: true)]
        let closed = Self.project(rows)
        #expect(closed.items.map(\.id) == ["agents-call-1"])
        #expect(closed.items[0].plainText == "Handed out 3 · Checking part 1 · ✓ Checking part 2 · ✕ Checking part 3")
        #expect(closed.groupIDByRawItemID["call-2"] == "agents-call-1")

        let open = Self.project(rows, expanded: ["agents-call-1"])
        #expect(open.items.map(\.id) == ["agents-call-1", "call-1", "call-2", "call-3"])
        #expect(open.items.map(\.depth) == [0, 1, 1, 1])
        // Notes and calls around it fold without taking it along.
        let read = { (id: String) in TranscriptItem(id: id, payload: .tool(PeekToolCall(
            id: 9, name: "read_file", detail: id, failed: false, elapsedSeconds: 1, command: ""), isExpanded: false)) }
        let settled = [
            Self.prose("note", "Looking."), read("r1"),
            Self.delegation(2, running: false), Self.delegation(3, running: false), read("r2"),
        ]
        let folded = ToolGrouper.project(
            rawItems: settled, groupTools: true, expandedGroupIDs: [], absorbPulses: [:], demoteNotes: true)
        #expect(folded.items.contains { $0.id == "agents-call-2" })
        // Nested calls are found through the line too: their own row isn't on display.
        let nested = Self.project([rows[0], Self.delegation(9, running: false, depth: 1), rows[1]])
        #expect(nested.groupIDByRawItemID["call-9"] == "agents-call-1")
        // One on its own is its own line.
        #expect(Self.project([rows[0]]).items.map(\.id) == ["call-1"])
    }

    private static func reported(_ id: Int, after anchor: String? = nil) -> TranscriptItem {
        let result = "---\nworker_id: w\(id)\n---\n\nFound \(id)."
        var prompt = WorkerPrompt.report(name: "delegate_task", result: result)
        prompt?.afterItemID = anchor
        return TranscriptItem(id: "call-\(id)", payload: .tool(PeekToolCall(
            id: id, name: "delegate_task", detail: "worker · checking part \(id) → Completed", failed: false,
            elapsedSeconds: 2, command: "", output: result, workerPrompt: prompt), isExpanded: false))
    }

    /// The panel over the editor links to reports, so the scrollback has no lines for them.
    @Test func reportsAddNoLinesToTheScrollback() {
        let rows = [Self.reported(1), Self.reported(2, after: "said"), Self.prose("said", "Meanwhile.")]
        #expect(Self.project(rows).items.map(\.id) == ["agents-call-1", "said"])
        #expect(Self.project(rows, expanded: ["agents-call-1"]).items.map(\.id) == ["agents-call-1", "call-1", "call-2", "said"])
        #expect(Self.project([rows[1], rows[2]]).items.map(\.id) == ["call-2", "said"])
    }

    @Test func aSecondAgentLeavesTheRowTheReaderOpenedOpen() {
        let (scroll, doc) = Self.transcript()
        defer { withExtendedLifetime(scroll) {} }
        doc.upsertItem(Self.delegation(1, running: true))
        doc.upsertItem(Self.delegation(9, running: false, depth: 1))
        doc.toggleExpansionForAccessibility(id: "call-1")
        #expect(doc.indexOfItem(id: "call-9") != nil)
        doc.upsertItem(Self.delegation(2, running: true))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "agents-call-1") != nil)
        #expect(doc.indexOfItem(id: "call-9") != nil)
    }

    @Test func theSharedLineSaysHowItsAgentsEnded() throws {
        let line = Self.project([
            Self.delegation(1, running: true), Self.delegation(2, running: false),
            Self.delegation(3, running: false, failed: true),
        ]).items[0]
        guard case .toolGroup(let payload) = line.payload else { Issue.record("no line"); return }
        #expect(ToolGroupCardView.statusLabel(for: payload) == "1 of 3 sub-agents done, 1 did not finish")
    }
}
