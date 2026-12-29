import AppKit
import Testing
@testable import Pcode

/// Titled steps merged into one line (`ThinkingSteps`).
@MainActor struct ThinkingStepsTests {
    private static func thought(_ id: String, _ text: String, streaming: Bool = false) -> TranscriptItem {
        TranscriptItem(id: id, payload: .thinking(ThinkingPayload(text: text, isStreaming: streaming)), spacingAfter: 0)
    }

    private static func call(
        _ id: Int, name: String = "read_file", failed: Bool = false, running: Bool = false, job: Bool = false
    ) -> TranscriptItem {
        TranscriptItem(
            id: "call-\(id)",
            payload: .tool(PeekToolCall(
                id: id, name: name, detail: "a\(id).py", failed: failed, elapsedSeconds: running ? nil : 1, command: "",
                isRunning: running, startedAt: running ? Date() : nil, isBackgroundJob: job), isExpanded: false),
            spacingAfter: 5)
    }

    private static func prose(_ id: String) -> TranscriptItem {
        TranscriptItem(id: id, payload: .prose(markdown: "Done.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10)
    }

    private func project(_ rows: [TranscriptItem], open: Set<String> = []) -> ToolGrouper.Projection {
        ToolGrouper.project(rawItems: rows, groupTools: true, expandedGroupIDs: open, absorbPulses: [:])
    }

    private func line(_ item: TranscriptItem?) -> String? {
        guard case .thinking(let thinking)? = item?.payload else { return nil }
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let type = TypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        return ThinkingCardView.attributedText(for: thinking, typography: type, theme: theme).string
    }

    private static func document() -> (TranscriptScrollView, TranscriptDocumentView) {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scroll = TranscriptScrollView(typography: .shared, theme: theme)
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.showThinking = true
        doc.groupTools = true
        doc.demoteNotes = false
        doc.autoExpand = []
        doc.cardHolds.minimumLiveCardSeconds = 0
        return (scroll, doc)
    }

    @Test func titledStepsBecomeOneLineOverOneGroup() throws {
        let rows = [Self.thought("a", "**Reading code**"), Self.call(1), Self.call(2, failed: true),
                    Self.thought("b", "**Checking pins**"), Self.thought("c", "### Watching results"), Self.call(3)]
        let shown = project(rows)
        #expect(shown.items.map(\.id) == ["steps-a", "tool-group-call-1"])
        #expect(line(shown.items.first) == "Watching results · 2 earlier steps")
        guard case .toolGroup(let group) = shown.items[1].payload else { Issue.record("no group"); return }
        #expect(group.totalCount == 3 && group.failedCount == 1)
        #expect(shown.groupIDByRawItemID["b"] == "steps-a")

        let open = project(rows, open: ["steps-a"])
        #expect(open.items.map(\.id) == ["steps-a", "a", "tool-group-call-1", "b", "c", "call-3"])
        #expect(line(open.items.first) == "3 steps")
    }

    @Test func onlyTitlesMerge() {
        let one = [Self.thought("a", "**Reading**"), Self.call(1), Self.prose("m1-b0")]
        #expect(project(one).items.map(\.id) == ["a", "call-1", "m1-b0"])
        // A written-out thought and a message each end a run; calls before a title are not its own.
        let mixed = [Self.call(1), Self.thought("a", "**Reading**"), Self.call(2), Self.thought("p", "Hmm, let me look."),
                     Self.thought("b", "**Writing**"), Self.call(3), Self.prose("m1-b0"), Self.thought("c", "**Testing**")]
        #expect(project(mixed).items.map(\.id) == mixed.map(\.id))
        // A title with no words yet leaves the one before standing.
        let starting = [Self.thought("a", "**Reading**"), Self.thought("b", "**Writing**"), Self.thought("c", "**", streaming: true)]
        #expect(line(project(starting).items.first) == "Writing · 1 earlier step")
    }

    @Test func jobsAndSubAgentsStayInView() {
        let rows = [Self.thought("a", "**Building**"), Self.call(1, name: "shell", running: true, job: true),
                    Self.thought("b", "**Waiting**"), Self.call(2, running: true)]
        let ids = project(rows).items.map(\.id)
        #expect(ids.first == "steps-a")
        #expect(ids.contains("call-1") && ids.contains("call-2"))
    }

    /// Live, a new step changes the line's words and moves nothing; opening it lists the steps.
    @Test func aNewStepMovesNothingAndTheLineOpens() throws {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        func top(_ id: String) -> CGFloat? {
            doc.items.firstIndex { $0.id == id }.map { doc.layoutEngine.entries[$0].yOffset }
        }
        doc.upsertItem(Self.thought("a", "**Reading code**"), reveal: true)
        doc.upsertItem(Self.call(1), reveal: true)
        let before = try #require(top("call-1"))
        let long = "**Checking whether every one of the pinned versions still matches the lock file in here**"
        for end in [2, 5, 12, long.count] {
            doc.upsertItem(Self.thought("b", String(long.prefix(end)), streaming: end < long.count), reveal: true)
            #expect(top("call-1") == before)
            #expect(doc.items.count == 2)
        }
        #expect(doc.items.map(\.id) == ["steps-a", "call-1"])
        doc.upsertItem(Self.call(2), reveal: true)
        #expect(doc.items.map(\.id) == ["steps-a", "tool-group-call-1"])

        doc.toggleExpansionForAccessibility(id: "steps-a")
        #expect(doc.items.map(\.id) == ["steps-a", "a", "call-1", "b", "call-2"])
        doc.toggleExpansionForAccessibility(id: "steps-a")
        #expect(doc.items.map(\.id) == ["steps-a", "tool-group-call-1"])
        // A thought that turns out to be written out leaves the line.
        doc.upsertItem(Self.thought("c", "**Pins**", streaming: true), reveal: true)
        #expect(line(doc.items.first) == "Pins · 2 earlier steps")
        doc.upsertItem(Self.thought("c", "**Pins**\n\nThey all match."), reveal: true)
        #expect(doc.items.map(\.id) == ["steps-a", "tool-group-call-1", "c"])
    }

    /// While the line is open, its count follows titles as they arrive and are written out.
    @Test func anOpenLineKeepsUpWithTheSteps() {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        doc.setItems([Self.thought("a", "**Reading**"), Self.call(1), Self.thought("b", "**Writing**")], pinToBottom: true)
        doc.toggleExpansionForAccessibility(id: "steps-a")
        doc.upsertItem(Self.thought("c", "**", streaming: true), reveal: true)
        #expect(line(doc.items.first) == "2 steps")
        doc.upsertItem(Self.thought("c", "**Pins", streaming: true), reveal: true)
        #expect(line(doc.items.first) == "3 steps")
        doc.upsertItem(Self.thought("c", "**Pins**\n\nThey", streaming: true), reveal: true)
        #expect(line(doc.items.first) == "2 steps")
    }

    /// Opening the steps never closes calls the reader had open.
    @Test func openingTheStepsKeepsTheirCallsOpen() {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        doc.setItems([Self.thought("a", "**Reading**"), Self.call(1), Self.call(2),
                      Self.thought("b", "**Writing**"), Self.call(3), Self.call(4)], pinToBottom: true)
        doc.toggleExpansionForAccessibility(id: "tool-group-call-1")
        doc.toggleExpansionForAccessibility(id: "steps-a")
        for id in 1...4 { #expect(doc.items.contains { $0.id == "call-\(id)" }) }
    }
}
