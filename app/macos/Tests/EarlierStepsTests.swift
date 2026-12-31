import AppKit
import Testing
@testable import Pcode

/// The steps a running turn has moved on from, in one row over the one it is on.
@MainActor struct EarlierStepsTests {
    let scroll: TranscriptScrollView
    let window: NSWindow
    let reducer: TranscriptEventReducer
    var doc: TranscriptDocumentView { scroll.transcriptDocumentView }

    init() {
        scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .white, foreground: .black))
        scroll.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        reducer = TranscriptEventReducer(documentView: scroll.transcriptDocumentView)
        doc.showThinking = true
        doc.groupTools = true
        doc.demoteNotes = false
        doc.foldsThoughts = true
        doc.foldsFinishedWork = true
        doc.foldsSections = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        doc.setTurnLive(true) { _ in NSView() }
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
    }

    // MARK: Helpers

    private func think(_ text: String, reveal: Bool = false) {
        for part in [text.prefix(5), text.dropFirst(5)] { reducer.apply(.thinkingDelta(String(part)), reveal: reveal) }
        reducer.apply(.thinking(text: text, elapsedSeconds: 4), reveal: reveal)
    }

    private func start(_ id: String) {
        reducer.apply(
            .toolStarted(callID: id, parentCallID: "", name: "read_file", detail: "\(id).py", command: "", purpose: ""),
            reveal: false)
    }

    private func item(_ id: String, running: Bool = false) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: .tool(
                PeekToolCall(
                    id: 1, name: "shell", detail: "make", failed: false, elapsedSeconds: running ? nil : 1,
                    command: "make", output: "", isRunning: running, startedAt: running ? Date() : nil),
                isExpanded: false),
            spacingAfter: 5)
    }

    private func thought(_ id: String, _ text: String = "Why this.", streaming: Bool = false) -> TranscriptItem {
        TranscriptItem(id: id, payload: .thinking(ThinkingPayload(text: text, isStreaming: streaming)), spacingAfter: 6)
    }

    private func prose(_ id: String, answer: Bool = false) -> TranscriptItem {
        TranscriptItem(
            id: "\(id)-b0",
            payload: .prose(markdown: id, referenceDefinitions: "", copyMarkdown: id, showCopyButton: answer),
            spacingAfter: 10)
    }

    private let prompt = TranscriptItem(
        id: "p", payload: .prompt(label: "", text: "Go", isSide: false), isMainTurnPrompt: true)

    private func project(
        _ rows: [TranscriptItem], held: Set<String> = [], expanded: Set<String> = [], foldFinishedWork: Bool = false
    ) -> ToolGrouper.Projection {
        ProjectionInputs(
            groupTools: true, expandedGroupIDs: expanded, foldFinishedWork: foldFinishedWork, foldSteps: true,
            heldSectionIDs: held).project(rows)
    }

    private func title(_ projection: ToolGrouper.Projection) -> String? {
        guard case .toolGroup(let group)? = projection.items.first(where: EarlierSteps.isRow)?.payload else { return nil }
        return group.section?.title
    }

    // MARK: What folds

    @Test func everyStepButTheLatestFoldsIntoOneRow() {
        let rows = [prompt, thought("a"), item("a1"), item("a2"), thought("b"), item("b1"), thought("c"), item("c1", running: true)]
        let shown = project(rows)
        #expect(shown.items.map(\.id) == ["p", "earlier-steps-a", "c", "c1"])
        #expect(title(shown) == "2 earlier steps")
        if case .toolGroup(let group) = shown.items[1].payload { #expect(group.totalCount == 3) }
        #expect(["a", "a1", "a2", "b", "b1"].allSatisfy { shown.groupIDByRawItemID[$0] == "earlier-steps-a" })

        // Open, it is the steps in order, each thought over its calls.
        let open = project(rows, expanded: ["earlier-steps-a"])
        #expect(open.items.map(\.id) == ["p", "earlier-steps-a", "a", "tool-group-a1", "b", "tool-group-b1", "c", "c1"]
            || open.items.map(\.id) == ["p", "earlier-steps-a", "a", "tool-group-a1", "b", "b1", "c", "c1"])
    }

    @Test func aSingleStepAndCallsBeforeTheFirstThoughtStay() {
        #expect(title(project([prompt, item("x"), thought("a"), item("a1")])) == nil)
        let ids = project([prompt, item("x"), item("y"), thought("a"), item("a1"), thought("b")]).items.map(\.id)
        #expect(ids == ["p", "tool-group-x", "earlier-steps-a", "b"])
    }

    @Test func workStillRunningKeepsItsRow() {
        let shown = project([prompt, thought("a"), item("a1"), item("a2", running: true), thought("b", streaming: true)])
        #expect(shown.items.map(\.id) == ["p", "earlier-steps-a", "a2", "b"])
    }

    @Test func aMessageEndsTheRun() {
        let shown = project([prompt, thought("a"), item("a1"), prose("m"), thought("b"), item("b1")])
        #expect(title(shown) == "1 step")
        #expect(shown.items.last?.id != "m-b0")
    }

    @Test func titlesAloneKeepTheirOwnLine() {
        let titles = [prompt, thought("a", "**One**"), item("a1"), thought("b", "**Two**"), item("b1")]
        #expect(title(project(titles)) == nil)
        // Under a written-out thought they fold with the rest, each counted.
        #expect(title(project(titles + [thought("c")])) == "2 earlier steps")
    }

    @Test func aHeldStepStays() {
        let rows = [prompt, thought("a"), item("a1"), thought("b"), item("b1"), thought("c")]
        let leading = project(rows, held: ["a"]).items.map(\.id)
        #expect(leading.prefix(3) == project(Array(rows.prefix(3))).items.map(\.id).prefix(3))
        #expect(leading.suffix(2) == ["earlier-steps-b", "c"])
        let reading = project(rows, held: ["b"])
        let answered = project(rows + [prose("reply")], held: ["b"])
        #expect(reading.items[1].spacingAfter == answered.items[1].spacingAfter)
        let ids = reading.items.map(\.id)
        #expect(ids.starts(with: ["p", "earlier-steps-a", "b"]))
        #expect(title(project(rows, held: ["b"])) == "1 earlier step")
    }

    @Test func workedForOpensStraightToTheSteps() {
        let rows = [prompt, thought("a"), item("a1"), thought("b"), item("b1"), prose("answer", answer: true)]
        let shown = project(rows, expanded: [TurnWork.idPrefix + "p"], foldFinishedWork: true)
        #expect(title(shown) == nil)
        #expect(shown.items.contains { $0.id == "a" } && shown.items.contains { $0.id == "b" })
    }

    /// Without a call there is no "Worked for", so the end of the turn leaves the steps folded.
    @Test func aTurnWithoutCallsKeepsItsStepsFolded() {
        let rows = [prompt, thought("a"), thought("b"), prose("answer", answer: true)]
        #expect(project(rows, foldFinishedWork: true).items.map(\.id) == ["p", "earlier-steps-a", "b", "answer-b0"])
    }

    // MARK: Live

    @Test func aTitleFoldsTheStepBeforeItWithItsFirstWord() throws {
        think(ThoughtFoldTests.long)
        start("t1")
        let id = try #require(doc.items.first { $0.kind == .thinking }?.id)
        reducer.apply(.thinkingDelta("**"), reveal: true)
        #expect((doc.mountedRow(forItemID: id) as? ThinkingCardView)?.look == .live)
        reducer.apply(.thinkingDelta("Checking"), reveal: true)
        #expect(doc.item(withID: id) == nil)
        #expect(doc.items.contains(where: EarlierSteps.isRow))
    }

    @Test func aThoughtOverRunningCallsIsOpenAfterAReload() throws {
        doc.setItems([prompt, thought("a", ThoughtFoldTests.long), item("a1", running: true)], pinToBottom: true)
        #expect((doc.mountedRow(forItemID: "a") as? ThinkingCardView)?.look == .live)
        doc.setItems([prompt, thought("a", ThoughtFoldTests.long), item("a1")], pinToBottom: true)
        #expect((doc.mountedRow(forItemID: "a") as? ThinkingCardView)?.look == .folded)
    }

    @Test func theThoughtStaysOpenWhileItsCallsRun() throws {
        think(ThoughtFoldTests.long)
        start("t1")
        let id = try #require(doc.items.first { $0.kind == .thinking }?.id)
        #expect((doc.mountedRow(forItemID: id) as? ThinkingCardView)?.look == .live)
        #expect(doc.items.map(\.id).suffix(3) == [id, LiveHeading.rowID, "call-t1"])
        reducer.apply(.thinkingDelta("Now "), reveal: false)
        #expect(doc.item(withID: id) == nil)
        #expect(doc.items.last?.id == LiveHeading.rowID)
    }

    @Test func manualCollapseWhileRunning() throws {
        think(ThoughtFoldTests.long)
        start("read")
        let id = try #require(doc.awakeThoughtID)
        let card = try #require(doc.mountedRow(forItemID: id) as? ThinkingCardView)
        #expect(card.isExpandable)
        doc.toggleExpansionForAccessibility(id: id)
        #expect(card.look == .folded)
        doc.toggleExpansionForAccessibility(id: id)
        #expect(card.look == .open)
    }

    @Test func thoughtOnlySummaryCanOpen() throws {
        doc.setItems([prompt, thought("a"), thought("b")], pinToBottom: true)
        let group = try #require(doc.mountedRow(forItemID: "earlier-steps-a") as? ToolGroupCardView)
        #expect(!group.tapButton.isHidden)
        group.tapButton.performClick(nil)
        #expect(doc.items.contains { $0.id == "a" })
    }

    @Test func theGapIsBoundedAndConsumedByGrowth() throws {
        for paragraph in 0..<12 { reducer.apply(.message(markdown: "Paragraph \(paragraph)."), reveal: false) }
        think(ThoughtFoldTests.long)
        // Two calls are a group, which the spinner heads: the rows then change places one for one.
        for id in ["t1", "t2"] { doc.upsertItem(item(id), reveal: false) }
        // Nothing ticks the glide here.
        doc.following.stopGliding()
        doc.settleAtTrueBottom()
        func spinnerY() throws -> CGFloat {
            let index = try #require(doc.items.firstIndex { $0.id == doc.liveHeadingID })
            return doc.layoutEngine.entries[index].yOffset - scroll.contentView.bounds.minY
        }
        let before = try spinnerY()
        reducer.apply(.thinkingDelta("Next"), reveal: true)
        scroll.layoutSubtreeIfNeeded()
        let after = try spinnerY()
        #expect(after < before)
        let index = try #require(doc.items.lastIndex { $0.kind == .thinking })
        let height = doc.layoutEngine.entries[index].height
        #expect(height < 160)
        #expect(doc.layoutEngine.entries[index].minHeight > 0)
        reducer.apply(.thinkingDelta("\nMore"), reveal: true)
        #expect(try abs(spinnerY() - after) < 1)
        // However it got there, no room is left over the answer.
        reducer.apply(.thinking(text: "Next\nMore", elapsedSeconds: 1), reveal: true)
        reducer.apply(.message(markdown: "The answer."), reveal: true)
        for (row, entry) in zip(doc.items, doc.layoutEngine.entries) where row.kind == .thinking {
            #expect(entry.height < 40)
        }
    }

    /// The view glides to each line a thought gains; the spinner under it doesn't bob with it.
    @Test func theSpinnerStaysStillAsTheThoughtGrows() throws {
        for paragraph in 0..<12 { reducer.apply(.message(markdown: "Paragraph \(paragraph)."), reveal: false) }
        let heading = NSView()
        doc.setTurnLive(false) { _ in heading }
        doc.setTurnLive(true) { _ in heading }
        reducer.apply(.thinkingDelta(ThoughtFoldTests.long), reveal: true)
        doc.following.stopGliding()
        doc.settleAtTrueBottom()
        func spinnerY() -> CGFloat { heading.frame.minY - scroll.contentView.bounds.minY }
        let before = spinnerY()
        reducer.apply(.thinkingDelta("\n\nAnother line."), reveal: true)
        #expect(doc.following.glideDistance > 10)
        #expect(abs(spinnerY() - before) < 1)
        let thought = try #require(doc.items.last { $0.kind == .thinking })
        let card = try #require(doc.mountedRow(forItemID: thought.id) as? ThinkingCardView)
        #expect(card.concealedTail > 10)
        for _ in 0..<400 where doc.following.isGliding { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
        #expect(card.concealedTail == 0)
        #expect(abs(spinnerY() - before) < 1)
    }

    /// Nothing scrolls on to a thought's last lines once the pane is left, so they show at once.
    @Test func leavingThePaneShowsTheWholeThought() throws {
        for paragraph in 0..<12 { reducer.apply(.message(markdown: "Paragraph \(paragraph)."), reveal: false) }
        reducer.apply(.thinkingDelta(ThoughtFoldTests.long), reveal: true)
        doc.following.stopGliding()
        doc.settleAtTrueBottom()
        reducer.apply(.thinkingDelta("\n\nAnother line."), reveal: true)
        let thought = try #require(doc.items.last { $0.kind == .thinking })
        let card = try #require(doc.mountedRow(forItemID: thought.id) as? ThinkingCardView)
        #expect(card.concealedTail > 10)
        doc.setPaneActive(false)
        #expect(card.concealedTail == 0)
    }

    @Test func aStepTheReaderHasSelectedTextInStays() throws {
        think(ThoughtFoldTests.long)
        start("t1")
        let index = try #require(doc.items.firstIndex { $0.kind == .thinking })
        let id = doc.items[index].id
        doc.textSelection.select(TranscriptSelection(
            anchor: .init(itemIndex: index, utf16Offset: 4), focus: .init(itemIndex: index, utf16Offset: 40)))
        think("Something else entirely.")
        #expect(doc.item(withID: id) != nil)
        #expect((doc.mountedRow(forItemID: id) as? ThinkingCardView)?.look == .open)
        doc.textSelection.select(nil)
        think(String(repeating: ThoughtFoldTests.long, count: 5))
        doc.scrollToBottomAndPin()
        #expect(doc.folding.canFoldHeldSection(in: doc.foldContext))
    }

    /// Steps settle before the answer lands, so nothing under them pulls it up.
    @Test func theAnswerNeverMovesUp() throws {
        for step in 0..<3 {
            think(ThoughtFoldTests.long, reveal: true)
            start("t\(step)")
        }
        var highest: CGFloat?
        for word in ["The ", "answer ", "is ", "here.\n\n", "And ", "more.\n\n", "Done."] {
            reducer.apply(.textDelta(word), reveal: true)
            scroll.layoutSubtreeIfNeeded()
            guard let index = doc.items.firstIndex(where: { $0.kind == .prose }) else { continue }
            let y = doc.layoutEngine.entries[index].yOffset - scroll.contentView.bounds.minY
            #expect(y >= (highest ?? y) - 0.5)
            highest = y
        }
        #expect(highest != nil)
    }
}
