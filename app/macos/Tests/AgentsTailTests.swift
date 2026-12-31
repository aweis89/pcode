import AppKit
import Testing
@testable import Pcode

@MainActor
struct AgentsTailTests {
    private static func agent(
        _ id: Int, status: InspectorAgentItem.Status = .running, question: String? = nil
    ) -> InspectorAgentItem {
        InspectorAgentItem(
            id: "w\(id)", workerID: "w\(id)", role: "checking part \(id)", detail: "checking part \(id)",
            activityPhase: "Reading", model: "claude:claude-opus-5-6", status: status,
            startedAt: Date(timeIntervalSinceNow: -10), pendingQuestion: question, createdSequence: id, turnIndex: 1)
    }

    private static func tail(_ count: Int, idle: Bool = false) -> AgentsTail {
        .build(agents: (1...count).map { agent($0) }, isLeadBusy: !idle)
    }

    @Test func listsRunningAgentsInTheOrderTheyWereDelegated() {
        let tail = AgentsTail.build(
            agents: [Self.agent(3), Self.agent(1), Self.agent(2, status: .completed)], isLeadBusy: true)
        #expect(tail.rows.map(\.id) == ["w1", "w3"])
        #expect(tail.height == AgentsTail.headerHeight + 2 * AgentsTail.rowHeight)
        #expect(!tail.isLeadIdle)
        #expect(AgentsTail.build(agents: [], isLeadBusy: false).height == 0)
        // Four fit without a row to count one more.
        #expect(Self.tail(4).rows.count == 4 && Self.tail(4).hiddenCount == 0)
    }

    @Test func aQuestionNeverHidesBehindTheCount() {
        var agents = (1...8).map { Self.agent($0) }
        agents[6] = Self.agent(7, question: "Which one?")
        let tail = AgentsTail.build(agents: agents, isLeadBusy: true)
        #expect(tail.rows.map(\.id) == ["w1", "w2", "w7"])
        #expect(tail.hiddenCount == 5 && tail.count == 8 && tail.questionCount == 1)
        #expect(tail.question?.id == "w7")
        #expect(tail.height == Self.tail(8).height)

        // More questions than places: every place shows one.
        let asking = AgentsTail.build(agents: (1...8).map { Self.agent($0, question: "?") }, isLeadBusy: true)
        #expect(asking.rows.map(\.id) == ["w1", "w2", "w3"] && asking.questionCount == 8)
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

    /// Where a row is on screen, from the viewport's top.
    private static func y(_ id: String, _ doc: TranscriptDocumentView, _ scroll: TranscriptScrollView) throws -> CGFloat {
        let index = try #require(doc.indexOfItem(id: id))
        return doc.layoutEngine.entries[index].yOffset - scroll.contentView.bounds.minY
    }

    @Test func agentsLeavingNeverMoveTheTextAbove() throws {
        let (scroll, doc) = Self.transcript()
        doc.setTurnLive(true) { _ in NSView() }
        scroll.agentsTail.show(Self.tail(3))
        doc.layoutSubtreeIfNeeded()
        let view = try #require(doc.agentsTailView)
        let last = try #require(doc.layoutEngine.entries.last)
        #expect(view.frame.minY >= last.yOffset + last.height)
        #expect(view.frame.height == Self.tail(3).height)
        let answer = try Self.y("row-29", doc, scroll), header = view.frame.minY

        for count in [2, 1] {
            scroll.agentsTail.show(Self.tail(count))
            doc.layoutSubtreeIfNeeded()
            #expect(abs(try Self.y("row-29", doc, scroll) - answer) < 0.5)
            #expect(view.frame.minY == header)
        }
        scroll.agentsTail.show(AgentsTail())
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try Self.y("row-29", doc, scroll) - answer) < 0.5)
        #expect(view.isHidden && doc.agentsTailTop == nil)
    }

    @Test func theSectionStaysPutWhenTheLiveHeadingStepsAside() throws {
        let (scroll, doc) = Self.transcript()
        scroll.agentsTail.show(Self.tail(2))
        doc.setTurnLive(true) { _ in NSView() }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID != nil)
        let top = try #require(doc.agentsTailTop)
        let answer = try Self.y("row-29", doc, scroll)
        // The lead only waits now: the section has the spinner instead.
        scroll.agentsTail.show(Self.tail(2, idle: true))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == nil)
        #expect(doc.agentsTailTop == top)
        #expect(abs(try Self.y("row-29", doc, scroll) - answer) < 0.5)
        // Text takes the room the heading left.
        doc.upsertItem(Self.prose("next", "A line."))
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(doc.agentsTailTop) >= top)
    }

    @Test func scrolledAwayTheHeaderStaysAtTheBottomEdge() throws {
        let (scroll, doc) = Self.transcript()
        scroll.jumpControlInRow = true
        scroll.agentsTail.show(Self.tail(3))
        doc.layoutSubtreeIfNeeded()
        #expect(!scroll.agentsTail.isStuck)
        let clip = scroll.contentView
        // The header itself is still in view.
        doc.unpinFromBottom()
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY - 30))
        scroll.agentsTail.place()
        #expect(!scroll.agentsTail.isStuck)
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY - 200))
        scroll.agentsTail.place()
        #expect(scroll.agentsTail.isStuck)
        doc.refreshJumpToBottomVisibility()
        // It has its own Latest.
        #expect(!scroll.showsLatest && !scroll.isJumpToBottomVisible)
        scroll.jumpToBottomPressed()
        scroll.agentsTail.place()
        #expect(!scroll.agentsTail.isStuck)
    }

    @Test func theResultStaysAboveTheAgents() throws {
        let (scroll, doc) = Self.transcript()
        let result = NSView()
        doc.installResultFooter(result)
        doc.setResultFooterHeight(80)
        scroll.agentsTail.show(Self.tail(2, idle: true))
        doc.layoutSubtreeIfNeeded()
        let view = try #require(doc.agentsTailView)
        #expect(result.frame.height == 80)
        #expect(view.frame.minY >= result.frame.maxY)
        #expect(view.frame.maxY <= doc.layoutEngine.totalHeight)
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
        // One on its own is its own line.
        #expect(Self.project([rows[0]]).items.map(\.id) == ["call-1"])
    }
}
