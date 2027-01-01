import AppKit
import Testing
@testable import Pcode

/// Written-out thoughts: open while the model thinks and runs the calls they led to, folded to
/// two lines once it moves on.
@MainActor struct ThoughtFoldTests {
    static let long = Array(repeating: "The query matches values rather than labels, so it returns nothing here.", count: 12)
        .joined(separator: " ")

    let scroll: TranscriptScrollView
    let window: NSWindow
    let reducer: TranscriptEventReducer
    var doc: TranscriptDocumentView { scroll.transcriptDocumentView }

    init() {
        scroll = TranscriptScrollView(
            typography: .shared, theme: .make(background: .white, foreground: .black))
        scroll.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        reducer = TranscriptEventReducer(documentView: scroll.transcriptDocumentView)
        doc.showThinking = true
        doc.foldsThoughts = true
        doc.groupTools = true
        doc.foldsFinishedWork = true
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
    }

    private var thoughts: [(id: String, payload: ThinkingPayload)] {
        doc.items.compactMap { item in
            if case .thinking(let payload) = item.payload { return (item.id, payload) }
            return nil
        }
    }

    private var card: ThinkingCardView? {
        thoughts.first.flatMap { doc.mountedRow(forItemID: $0.id) as? ThinkingCardView }
    }

    private var height: CGFloat { card?.frame.height ?? -1 }

    private func call(_ id: String) {
        reducer.apply(.toolStarted(callID: id, parentCallID: "", name: "read_file", detail: "a.py", command: "", purpose: ""), reveal: false)
    }

    private func note(_ text: String = "Next.") { reducer.apply(.message(markdown: text), reveal: false) }

    /// Showing every thought reaches the ones in finished turns, which fold again afterwards.
    @Test func showingEveryThoughtOpensFinishedTurns() {
        func finishTurn() {
            reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: false)
            for id in ["t1", "t2"] {
                call(id)
                reducer.apply(.toolSummary(
                    callID: id, parentCallID: "", name: "read_file", detail: "a.py", command: "", failed: false,
                    elapsedSeconds: 1, error: "", result: "", isBackgroundJob: false), reveal: false)
                // Two rows even with the thought hidden: a turn's only call isn't folded.
                note("Next.")
            }
            note("Done.")
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }
        doc.setThinking(.shown)
        finishTurn()
        for hides in [false, true] {
            let folded: ThinkingDisplay = hides ? .hidden : .autoCollapsed
            doc.setThinking(.autoCollapsed)
            doc.setThinking(folded)
            #expect(thoughts.isEmpty)
            #expect(doc.items.contains { $0.id.hasPrefix("turn-work-") })

            doc.setThinking(.shown)
            #expect(doc.thinkingBeforeShown == folded)
            #expect(thoughts.count == 1)
            #expect(card?.look == .open)
            #expect(!doc.items.contains { $0.id.hasPrefix("turn-work-") })
        }
    }

    @Test func foldsOnceSomethingFollows() throws {
        reducer.apply(.thinkingDelta(Self.long), reveal: false)
        #expect(card?.look == .live)
        reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: false)
        // Its last lines are still being read, and the model may think on.
        #expect(card?.look == .live)
        let open = height
        // Check the standalone preview, without the enclosing step summary.
        doc.groupTools = false
        // The calls it led to run under it.
        call("t1")
        #expect(card?.look == .live)
        #expect(height == open)
        note()
        #expect(card?.look == .folded)
        #expect(card?.isExpandable == true)
        #expect(height < open / 3)
        #expect(card?.textView.layer?.mask != nil)

        // The reader opens it and folds it again.
        doc.toggleExpansionForAccessibility(id: thoughts[0].id)
        #expect(card?.look == .open)
        #expect(height == open)
        doc.toggleExpansionForAccessibility(id: thoughts[0].id)
        #expect(card?.look == .folded)

        // The setting overrules both.
        doc.foldsThoughts = false
        #expect(card?.look == .open)
        doc.foldsThoughts = true
        #expect(card?.look == .folded)
    }

    @Test func foldsWhenTheTurnEndsAndInHistory() throws {
        reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.foldsFinishedWork = false
        #expect(card?.look == .folded)
        reducer.loadHistory([
            .turnStarted(prompt: "Go", isSide: false, runID: "r1"),
            .thinking(text: Self.long, elapsedSeconds: 6),
        ], showThinking: true)
        #expect(card?.look == .folded)
    }

    /// The thought has its final height before the answer is laid out, so nothing pulls it up.
    @Test func foldsBeforeTheAnswerLands() throws {
        for paragraph in 0..<6 { reducer.apply(.message(markdown: "Paragraph \(paragraph)."), reveal: false) }
        reducer.apply(.thinkingDelta(Self.long), reveal: true)
        reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: true)
        var highest: CGFloat?
        for word in ["The ", "answer ", "is ", "here.\n\n", "And ", "more ", "of ", "it.\n\n", "Done."] {
            reducer.apply(.textDelta(word), reveal: true)
            scroll.layoutSubtreeIfNeeded()
            guard let index = doc.items.lastIndex(where: { $0.kind == .prose }), index > doc.items.firstIndex(where: { $0.kind == .thinking })!
            else { continue }
            #expect(card?.look == .folded)
            #expect(!doc.shrinkHolds.isHolding(thoughts[0].id))
            let first = doc.items.firstIndex(where: { $0.kind == .thinking })! + 1
            let y = doc.layoutEngine.entries[first].yOffset
            #expect(y >= (highest ?? y))
            highest = y
        }
        #expect(highest != nil)
    }

    @Test func aThoughtTheReaderHasSelectedStaysOpen() throws {
        reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: false)
        let index = try #require(doc.items.firstIndex { $0.kind == .thinking })
        doc.textSelection.select(TranscriptSelection(
            anchor: .init(itemIndex: index, utf16Offset: 4), focus: .init(itemIndex: index, utf16Offset: 40)))
        note()
        #expect(card?.look == .open)
    }

    @Test func aThoughtThatFitsThePreviewHasNothingToOpen() throws {
        reducer.apply(.thinking(text: "Nothing was sent.", elapsedSeconds: 2), reveal: false)
        note()
        #expect(card?.look == .folded)
        #expect(card?.isExpandable == false)
        let folded = height
        doc.toggleExpansionForAccessibility(id: thoughts[0].id)
        #expect(card?.look == .folded)
        // Shown in full, it sits beside its label on one line.
        doc.foldsThoughts = false
        #expect(card?.look == .open)
        #expect(card?.isExpandable == false)
        #expect(height < folded * 2)
    }

    /// Folding one taller than the pane leaves nothing where the reader was looking.
    @Test func whatFollowsATallThoughtIsOnScreen() throws {
        for paragraph in 0..<6 { reducer.apply(.message(markdown: "Paragraph \(paragraph)."), reveal: false) }
        let tall = Array(repeating: Self.long, count: 6).joined(separator: "\n\n")
        reducer.apply(.thinking(text: tall, elapsedSeconds: 60), reveal: true)
        scroll.layoutSubtreeIfNeeded()
        #expect(height > scroll.frame.height)
        reducer.apply(.message(markdown: "The answer."), reveal: true)
        scroll.layoutSubtreeIfNeeded()
        let viewport = scroll.contentView.bounds
        let thought = try #require(card?.frame)
        let answer = try #require(doc.layoutEngine.entries.last)
        #expect(thought.minY >= viewport.minY)
        #expect(answer.yOffset >= viewport.minY && answer.yOffset + answer.height <= viewport.maxY)
    }

    @Test func foldsInAPaneNobodyIsLookingAt() {
        reducer.apply(.thinkingDelta(Self.long), reveal: true)
        doc.setPaneActive(false)
        reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: true)
        note()
        doc.setPaneActive(true)
        #expect(card?.look == .folded)
    }

    @Test func aNoteInTheMiddleOfAThoughtLeavesItProtected() throws {
        reducer.apply(.thinkingDelta(Self.long), reveal: false)
        reducer.apply(.warning("Slow connection."), reveal: false)
        reducer.apply(.thinking(text: Self.long, elapsedSeconds: 6), reveal: false)
        #expect(card?.look == .live)
        let index = try #require(doc.items.firstIndex { $0.kind == .thinking })
        doc.textSelection.select(TranscriptSelection(
            anchor: .init(itemIndex: index, utf16Offset: 4), focus: .init(itemIndex: index, utf16Offset: 40)))
        note()
        #expect(card?.look == .open)
    }

    @Test func aThoughtTheReaderFoldedOpensAgainAndCopiesWithItsLineBreaks() throws {
        doc.foldsThoughts = false
        reducer.apply(.thinking(text: "First.\n\nSecond.", elapsedSeconds: 2), reveal: false)
        note()
        let index = try #require(doc.items.firstIndex { $0.kind == .thinking })
        let open = doc.plainTextForCopy(at: index)
        #expect(open.contains("\n"))
        doc.toggleExpansionForAccessibility(id: thoughts[0].id)
        #expect(card?.look == .folded)
        #expect(doc.plainTextForCopy(at: index) == open)
        doc.toggleExpansionForAccessibility(id: thoughts[0].id)
        #expect(card?.look == .open)
    }

    @Test func blocksWithNothingBetweenThemAreOneThought() throws {
        reducer.apply(.thinking(text: "First.", elapsedSeconds: 9), reveal: false)
        reducer.apply(.thinkingDelta("Sec"), reveal: false)
        reducer.apply(.thinkingDelta("ond."), reveal: false)
        #expect(thoughts.map(\.payload.text) == ["First.\n\nSecond."])
        #expect(thoughts[0].payload.isStreaming)
        reducer.apply(.thinking(text: "Second.", elapsedSeconds: 5), reveal: false)
        #expect(thoughts.map(\.payload.elapsedSeconds) == [14])
        // A title heads the calls below it, and a call parts two thoughts.
        reducer.apply(.thinking(text: "**Checking pins**", elapsedSeconds: 1), reveal: false)
        call("t1")
        reducer.apply(.thinking(text: "Third.", elapsedSeconds: 1), reveal: false)
        #expect(thoughts.map(\.payload.text) == ["Third."])
        doc.toggleExpansionForAccessibility(id: try #require(doc.items.first(where: EarlierSteps.isRow)?.id))
        #expect(thoughts.map(\.payload.text) == ["First.\n\nSecond.", "**Checking pins**", "Third."])
    }

    /// Folded, a short list fits the preview, but only opening it shows it as a list.
    @Test func aFoldedListOpensAgain() {
        reducer.apply(.thinking(text: "- one\n- two", elapsedSeconds: 2), reveal: false)
        note()
        #expect(card?.look == .folded)
        #expect(card?.isExpandable == true)
        doc.toggleExpansionForAccessibility(id: thoughts[0].id)
        #expect(card?.look == .open)
        #expect(card?.isExpandable == true)
    }

    /// Opening a thought only adds lines: the ones in the preview stay where they are, and
    /// neither the clock nor "Thinking" becoming "Thought" rewraps the text.
    @Test func openingAThoughtLeavesItsFirstLinesInPlace() throws {
        let typography = Typography.shared.snapshot
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        func lines(_ look: ThinkingCardView.Look, _ payload: ThinkingPayload) -> [CGRect] {
            let card = ThinkingCardView()
            let text = ThinkingCardView.attributedText(
                for: payload, isFolded: look == .folded, typography: typography, theme: theme)
            _ = card.configure(
                thinking: payload, attributedText: text, width: 600, typography: typography, theme: theme,
                selectedRange: nil, look: look)
            return card.textView.lineFrames(limit: 2).frames.map { $0.offsetBy(dx: 0, dy: card.textView.frame.minY) }
        }
        let open = lines(.open, ThinkingPayload(text: Self.long, elapsedSeconds: 6))
        #expect(open.count == 2)
        #expect(lines(.folded, ThinkingPayload(text: Self.long, elapsedSeconds: 6)) == open)
        #expect(lines(.live, ThinkingPayload(text: Self.long, isStreaming: true, elapsedSeconds: 9)) == open)
        #expect(lines(.live, ThinkingPayload(text: Self.long, isStreaming: true, elapsedSeconds: 10)) == open)
        // Past a minute it makes more room once, not with each tick.
        let minute = lines(.live, ThinkingPayload(text: Self.long, isStreaming: true, elapsedSeconds: 61))
        #expect(lines(.live, ThinkingPayload(text: Self.long, isStreaming: true, elapsedSeconds: 88)) == minute)
        #expect(lines(.open, ThinkingPayload(text: Self.long, elapsedSeconds: 754)) == minute)
        // A list goes under the label, settled or not.
        for streaming in [false, true] {
            let list = lines(.live, ThinkingPayload(text: "- one\n- two", isStreaming: streaming, elapsedSeconds: 6))
            #expect(try #require(list.first).minY > open[0].minY + 10)
        }
    }

    @Test func foldedTextKeepsEveryCharacterInPlace() {
        let typography = Typography.shared.snapshot
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let payload = ThinkingPayload(text: "One **bold** claim.\n\n- a\n- b\n\nThen `code` 👍 done.")
        let open = ThinkingCardView.attributedText(for: payload, typography: typography, theme: theme).string
        let folded = ThinkingCardView.attributedText(for: payload, isFolded: true, typography: typography, theme: theme).string
        #expect(folded.utf16.count == open.utf16.count)
        let lineBreaks = folded.filter(\.isNewline)
        #expect(lineBreaks.isEmpty)
        #expect((folded as NSString).range(of: "code") == (open as NSString).range(of: "code"))
        let label = ThinkingCardView.labelText(
            for: ThinkingPayload(text: "x", elapsedSeconds: 65), typography: typography, theme: theme)
        #expect(label.string == "Thought 1m 5s")
    }
}
