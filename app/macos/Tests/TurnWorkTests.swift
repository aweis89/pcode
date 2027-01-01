import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// A finished turn's work folds into one "Worked for ..." row, and a short last word doesn't
/// take the Answer heading from the write-up it signs off.
@Suite(.serialized) struct TurnWorkTests {
    private static let writeUp = String(repeating: "The change is merged and the tests pass. ", count: 30)

    private static func prompt(_ id: String, _ text: String = "Do it", source: String = "", main: Bool = true)
        -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prompt(label: "", text: text, isSide: false), spacingAfter: 12,
            isMainTurnPrompt: main, promptSource: source)
    }

    private static func prose(_ message: String, _ text: String, answer: Bool = false) -> TranscriptItem {
        TranscriptItem(
            id: "\(message)-b0",
            payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: text, showCopyButton: answer),
            spacingAfter: answer ? 28 : 10)
    }

    private static func tool(_ id: String, name: String = "read_file", running: Bool = false, failed: Bool = false)
        -> TranscriptItem {
        TranscriptItem(
            id: "call-\(id)",
            payload: .tool(PeekToolCall(
                id: abs(id.hashValue % 10_000), name: name, detail: "a.swift", failed: failed,
                elapsedSeconds: running ? nil : 1, command: "", isRunning: running), isExpanded: false),
            spacingAfter: 5)
    }

    private static func finishedTurn(_ n: String) -> [TranscriptItem] {
        [prompt("p\(n)"), prose("m\(n)-note", "Looking first."), tool("\(n)a"), tool("\(n)b"),
         prose("m\(n)-note2", "Now the edit."), tool("\(n)c", name: "edit_file"), prose("m\(n)-answer", "Done.", answer: true)]
    }

    private static func project(
        _ rows: [TranscriptItem], itemized: Set<String> = [], expanded: Set<String> = [],
        elapsed: [String: Double] = [:]
    ) -> ToolGrouper.Projection {
        ProjectionInputs(
            groupTools: true, expandedGroupIDs: expanded, foldFinishedWork: true,
            itemizedTurnIDs: itemized, turnElapsed: elapsed).project(rows)
    }

    private static func group(_ item: TranscriptItem?) -> ToolGroupPayload? {
        if case .toolGroup(let payload)? = item?.payload { return payload }
        return nil
    }

    // MARK: Projection

    @Test func aFinishedTurnIsPromptOneLineAnswer() throws {
        let projection = Self.project(Self.finishedTurn("1"), elapsed: ["p1": 192])
        #expect(projection.items.map(\.id) == ["p1", "turn-work-p1", "m1-answer-b0"])
        let work = try #require(Self.group(projection.items[1]))
        #expect(work.plainSummaryText == "Worked for 3m 12s · 3 tools · 1 edit")
        #expect(work.fullSummaryText.contains("2 notes"))
        #expect(work.rowElapsedText == nil)
        // Every hidden row leads to the fold, tools inside a group included.
        for id in ["m1-note-b0", "call-1a", "call-1b", "m1-note2-b0", "call-1c"] {
            #expect(projection.groupIDByRawItemID[id] == "turn-work-p1")
        }
    }

    @Test func expandingShowsTheTurnAsItWas() {
        let rows = Self.finishedTurn("1")
        let itemized = Self.project(rows, itemized: ["p1"])
        #expect(!itemized.items.contains { $0.id == "turn-work-p1" })
        let open = Self.project(rows, expanded: ["turn-work-p1"])
        #expect(open.items.filter { $0.id != "turn-work-p1" } == itemized.items)
        #expect(open.groupIDByRawItemID == itemized.groupIDByRawItemID)
    }

    @Test func unfinishedAndToollessTurnsStay() {
        // No copy action: still running, failed or stopped.
        let unfinished = Array(Self.finishedTurn("1").dropLast()) + [Self.prose("m1-answer", "Done.")]
        #expect(!Self.project(unfinished).items.contains { $0.id.hasPrefix(TurnWork.idPrefix) })
        // A background job outliving its turn.
        var running = Self.finishedTurn("1")
        running[2] = Self.tool("1a", running: true)
        #expect(!Self.project(running).items.contains { $0.id.hasPrefix(TurnWork.idPrefix) })
        // One tool row is already one line.
        let short = [Self.prompt("p"), Self.tool("x"), Self.prose("a", "Yes.", answer: true)]
        #expect(Self.project(short).items.map(\.id) == ["p", "call-x", "a-b0"])
    }

    @Test func repliesToSteeringAndErrorsStayInView() {
        let error = TranscriptItem(id: "err", payload: .note(text: "Rate limited", tone: .error))
        let rows = [
            Self.prompt("p"), Self.prose("n1", "Looking."), Self.tool("a"), error,
            Self.tool("b"), Self.prose("n2", "Still looking."), Self.tool("b2"),
            Self.prompt("steer", "Also, why?", main: false), Self.prose("reply", "Because."),
            Self.tool("c"), Self.prose("n3", "Back to it."), Self.prose("a", "Done.", answer: true),
        ]
        #expect(Self.project(rows, elapsed: ["p": 60]).items.map(\.id) == [
            "p", "turn-work-p", "err", "turn-work-p#2", "steer", "reply-b0", "turn-work-p#3", "a-b0",
        ])
    }

    /// A message that arrives as the answer is finished keeps its turn going past that answer.
    @Test func anAnswerTheUserWroteRightAfterStaysInView() {
        func rows(_ next: TranscriptItem) -> [TranscriptItem] {
            [Self.prompt("p"), Self.prose("n", "Looking."), Self.tool("a"), Self.prose("first", "Four reasons."),
             next, Self.tool("b"), Self.tool("c"), Self.prose("a", "Yes.", answer: true)]
        }
        #expect(Self.project(rows(Self.prompt("steer", "Was it the terms?", main: false))).items.map(\.id) == [
            "p", "turn-work-p", "first-b0", "steer", "tool-group-call-b", "a-b0",
        ])
        // A job reporting in is not the user replying.
        #expect(Self.project(rows(Self.prompt("job", "[j1] exit 0", source: "event_group", main: false)))
            .items.map(\.id) == ["p", "turn-work-p", "a-b0"])
        // Nor are messages to and from a worker, which are calls drawn as prompts.
        for source in ["worker_message", "worker_question", "handback"] {
            let items = Self.project(rows(Self.prompt("w", "Skip the docs", source: source, main: false))).items
            #expect(!items.contains { $0.id == "first-b0" }, "\(source)")
        }
    }

    @Test func incrementalProjectionMatchesFull() {
        var projector = IncrementalProjector()
        var rows = Self.finishedTurn("1") + Self.finishedTurn("2")
        var inputs = ProjectionInputs(groupTools: true, foldFinishedWork: true)
        func check(_ unchanged: Int) {
            let joined = projector.project(rows: rows, unchangedPrefixCount: unchanged, inputs: inputs)
            #expect(IncrementalProjector.difference(joined, inputs.project(rows)) == nil)
        }
        check(0)
        rows += Self.finishedTurn("3")
        check(14)
        inputs.itemizedTurnIDs = ["p1"]
        check(rows.count)
        inputs.itemizedTurnIDs = []
        inputs.expandedGroupIDs = ["turn-work-p2"]
        check(rows.count)
        inputs.turnElapsed = ["p1": 75]
        check(rows.count)
    }

    // MARK: Sections

    private static func projectSections(
        _ rows: [TranscriptItem], closed: Set<String> = [], held: Set<String> = [], expanded: Set<String> = []
    ) -> ToolGrouper.Projection {
        ProjectionInputs(
            groupTools: true, expandedGroupIDs: expanded, foldFinishedWork: true, foldSections: true,
            closedSectionIDs: closed, heldSectionIDs: held).project(rows)
    }

    private static let runningTurn = [
        prompt("p"), tool("0"), prose("n1", "The **601** tests pass."), tool("a"), tool("b", failed: true),
        prose("n2", "Now the edit."), tool("c", name: "edit_file"),
    ]

    @Test func aSectionTheTurnMovedOnFromIsItsNote() throws {
        let projection = Self.projectSections(Self.runningTurn)
        #expect(projection.items.map(\.id) == ["p", "call-0", "work-section-n1-b0", "n2-b0", "call-c"])
        let section = try #require(Self.group(projection.items[2]))
        #expect(section.plainSummaryText == "The 601 tests pass.")
        #expect(section.rowElapsedText == "2 tools · 1 failed")
        for id in ["n1-b0", "call-a", "call-b"] {
            #expect(projection.groupIDByRawItemID[id] == "work-section-n1-b0")
        }
        // The last one folds only once something is about to follow it.
        let closed = Self.projectSections(Self.runningTurn, closed: ["work-section-n2-b0"])
        #expect(closed.items.map(\.id) == ["p", "call-0", "work-section-n1-b0", "work-section-n2-b0"])
        // Open, its rows follow it as they were.
        let open = Self.projectSections(Self.runningTurn, expanded: ["work-section-n1-b0"])
        #expect(open.items.filter { $0.id != "work-section-n1-b0" } == Self.project(Self.runningTurn).items)
        #expect(Self.projectSections(Self.runningTurn, held: ["work-section-n1-b0"]).items
            == Self.project(Self.runningTurn).items)
    }

    @Test func sectionsWorthReadingStay() {
        func folded(_ rows: [TranscriptItem]) -> [String] {
            Self.projectSections(rows).items.map(\.id).filter { $0.hasPrefix(WorkSection.idPrefix) }
        }
        let next = [Self.prose("n2", "Next."), Self.tool("z")]
        #expect(folded([Self.prompt("p"), Self.prose("n1", "Go."), Self.tool("a", running: true)] + next).isEmpty)
        #expect(folded([Self.prompt("p"), Self.prose("n1", Self.writeUp), Self.tool("a")] + next).isEmpty)
        #expect(folded([Self.prompt("p"), Self.prompt("steer", "Why?", main: false),
                        Self.prose("n1", "Because."), Self.tool("a")] + next).isEmpty)
        // A turn that a job started doesn't answer what was left unanswered before it.
        #expect(folded([Self.prompt("p"), Self.tool("x"), Self.prompt("steer", "Why?", main: false),
                        Self.prompt("wake", "[j1] make → exit 0 after 3s", source: "job"),
                        Self.prose("n1", "Built."), Self.tool("a")] + next) == ["work-section-n1-b0"])
        let resolved = TranscriptItem(id: "err", payload: .note(text: "Rate limited", tone: .resolvedError))
        #expect(Self.projectSections([Self.prompt("p"), Self.prose("n1", "Go."), Self.tool("a"), resolved] + next)
            .items.contains { $0.id == "err" })
        // An error is not part of the section it lands in.
        let error = TranscriptItem(id: "err", payload: .note(text: "Rate limited", tone: .error))
        let rows = [Self.prompt("p"), Self.prose("n1", "Go."), Self.tool("a"), error] + next
        #expect(Self.projectSections(rows).items.map(\.id) == ["p", "work-section-n1-b0", "err", "n2-b0", "call-z"])
    }

    @Test func aFinishedTurnFoldsItsSectionsToo() throws {
        let one = [Self.prompt("p"), Self.prose("n", "Looking."), Self.tool("a"), Self.prose("m", "Done.", answer: true)]
        #expect(Self.projectSections(one).items.map(\.id) == ["p", "turn-work-p", "m-b0"])
        for expanded: Set<String> in [[], ["work-section-m1-note-b0"]] {
            let projection = Self.projectSections(Self.finishedTurn("1"), expanded: expanded)
            #expect(projection.items.map(\.id) == ["p1", "turn-work-p1", "m1-answer-b0"])
            let work = try #require(Self.group(projection.items[1]))
            #expect(work.fullSummaryText == Self.group(Self.project(Self.finishedTurn("1")).items[1])?.fullSummaryText)
            #expect(projection.groupIDByRawItemID["call-1a"] == "turn-work-p1")
        }
    }

    @Test func incrementalSectionsMatchFull() {
        var projector = IncrementalProjector()
        let rows = Self.finishedTurn("1") + Self.finishedTurn("2") + Self.runningTurn
        var inputs = ProjectionInputs(groupTools: true, foldFinishedWork: true, foldSections: true)
        func check() {
            let joined = projector.project(rows: rows, unchangedPrefixCount: rows.count, inputs: inputs)
            #expect(IncrementalProjector.difference(joined, inputs.project(rows)) == nil)
        }
        check()
        inputs.expandedGroupIDs = ["turn-work-p1"]
        check()
        inputs.heldSectionIDs = ["work-section-m1-note-b0"]
        check()
        inputs.expandedGroupIDs.insert("work-section-m1-note2-b0")
        check()
        inputs.closedSectionIDs = ["work-section-n2-b0"]
        check()
        inputs.foldSections = false
        check()
    }

    // MARK: The fuller reply

    @Test func aShortLastWordLeavesTheHeadingOnTheWriteUp() throws {
        // As when an agent reports back after the write-up, which adds no row of its own.
        let rows = [Self.prompt("p"), Self.tool("a"), Self.prose("long", Self.writeUp),
                    Self.prose("short", "Already covered above.", answer: true)]
        #expect(Narration.latestAnswerStart(in: rows)?.messageID == "short")
        #expect(Narration.leadingAnswerStart(in: rows)?.messageID == "long")
        #expect(NativeCommands.messages(rows).filter { $0.role == .assistant }.map(\.text)
            == [Self.writeUp, "Already covered above."])

        // A tool call between the two makes the first a progress note.
        var worked = rows
        worked.insert(Self.tool("b"), at: 3)
        #expect(Narration.leadingAnswerStart(in: worked)?.messageID == "short")
        // A job's completion notice is not the model going back to work.
        var noticed = rows
        noticed.insert(TranscriptItem(
            id: "job-done",
            payload: .tool(PeekToolCall(
                id: 9, name: "JobFinished", detail: "", failed: false, elapsedSeconds: 1, command: "make",
                isJobFinished: true), isExpanded: false)), at: 3)
        #expect(Narration.leadingAnswerStart(in: noticed)?.messageID == "long")
        // A reply to a clean job signs off; one to a non-zero exit may be the news, rolled up or not.
        for (source, text, lead) in [("job", "[j1] make → exit 0 after 3s.", "long"),
                                     ("job", "[j1] make → exit 1 after 3s.", "short"),
                                     ("event_group", "2 jobs finished", "long"),
                                     ("event_group", "2 jobs finished · 1 non-zero exit", "short")] {
            var woken = rows
            woken.insert(Self.prompt("wake", text, source: source, main: false), at: 3)
            #expect(Narration.leadingAnswerStart(in: woken)?.messageID == lead)
        }
        // An answer of its own weight leads.
        let even = [Self.prose("long", Self.writeUp), Self.prose("second", Self.writeUp, answer: true)]
        #expect(Narration.leadingAnswerStart(in: even)?.messageID == "second")
        // A reply to a mid-turn message belongs to that message.
        let steered = [Self.prompt("p"), Self.prompt("steer", "Why?", main: false),
                       Self.prose("long", Self.writeUp), Self.prose("short", "Done.", answer: true)]
        #expect(Narration.leadingAnswerStart(in: steered)?.messageID == "short")
    }

    @Test func theFoldKeepsTheWriteUp() {
        let rows = [Self.prompt("p"), Self.prose("n", "Looking."), Self.tool("a"), Self.prose("long", Self.writeUp),
                    Self.prose("short", "Nothing else to do.", answer: true)]
        #expect(Self.project(rows).items.map(\.id) == ["p", "turn-work-p", "long-b0", "short-b0"])
    }

    // MARK: Document

    @MainActor private static func document(sections: Bool = false) -> (TranscriptScrollView, TranscriptDocumentView) {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scroll = TranscriptScrollView(typography: .shared, theme: theme)
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scroll.scrollerStyle = .overlay
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.groupTools = true
        doc.demoteNotes = false
        doc.foldsFinishedWork = true
        doc.foldsSections = sections
        doc.cardHolds.minimumLiveCardSeconds = 0
        return (scroll, doc)
    }

    @MainActor private static func screenY(
        _ id: String, _ doc: TranscriptDocumentView, _ scroll: TranscriptScrollView
    ) throws -> CGFloat {
        let index = try #require(doc.indexOfItem(id: id))
        return doc.layoutEngine.entries[index].yOffset - scroll.contentView.bounds.minY
    }

    /// Runs a live turn up to its last word: `notes` paragraphs of work, then the answer.
    @MainActor private static func runTurn(_ doc: TranscriptDocumentView, notes: Int, answer: String) {
        doc.beginStreamingTurn(prompt: "Go")
        for n in 0..<notes {
            doc.appendCompleteMessage(id: "note\(n)", markdown: "Progress note \(n) about the work so far.")
            doc.upsertItem(tool("t\(n)"), reveal: false)
        }
        doc.appendCompleteMessage(id: "answer", markdown: answer)
        doc.layoutSubtreeIfNeeded()
    }

    @Test @MainActor func historyLoadsFolded() {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        doc.setItems(Self.finishedTurn("1") + Self.finishedTurn("2"), pinToBottom: true)
        #expect(doc.items.map(\.id) == [
            "p1", "turn-work-p1", "m1-answer-b0", "p2", "turn-work-p2", "m2-answer-b0",
        ])
        // Find matches what is on display, so everything unfolds when Find covers everything.
        doc.findScope = .everything
        doc.isFinding = true
        #expect(doc.indexOfItem(id: "m1-note-b0") != nil)
        #expect(doc.revealItem(callID: "1a"))
        // The turn Find left on screen stays open.
        doc.isFinding = false
        #expect(doc.indexOfItem(id: "call-1a") != nil)
        doc.setItems(Self.finishedTurn("1"), pinToBottom: true)
        #expect(doc.revealItem(callID: "1a"))
        #expect(doc.indexOfItem(id: "call-1a") != nil)
    }

    @Test @MainActor func aSectionShrinksInPlaceAsTheNextNoteArrives() throws {
        let (scroll, doc) = Self.document(sections: true)
        defer { withExtendedLifetime(scroll) {} }
        doc.beginStreamingTurn(prompt: "Go")
        for n in 0..<30 {
            doc.appendCompleteMessage(id: "note\(n)", markdown: "Progress note \(n) about the work so far.")
            doc.layoutSubtreeIfNeeded()
            let id = "work-section-note\(n)-b0"
            #expect(doc.indexOfItem(id: id) == nil)
            let text = try Self.screenY("note\(n)-b0", doc, scroll)
            let above = n > 1 ? try Self.screenY("work-section-note\(n - 2)-b0", doc, scroll) : 0
            doc.upsertItem(Self.tool("t\(n)"), reveal: false)
            doc.upsertItem(Self.tool("u\(n)"), reveal: false)
            doc.layoutSubtreeIfNeeded()
            #expect(doc.indexOfItem(id: "note\(n)-b0") != nil)
            #expect(try Self.screenY("note\(n)-b0", doc, scroll) <= text + 0.5)
            if n > 1 { #expect(try Self.screenY("work-section-note\(n - 2)-b0", doc, scroll) <= above + 0.5) }
        }
        #expect(doc.items.filter { $0.id.hasPrefix(WorkSection.idPrefix) }.count == 29)
    }

    @Test @MainActor func sectionsWaitForTheReader() throws {
        let (scroll, doc) = Self.document(sections: true)
        defer { withExtendedLifetime(scroll) {} }
        Self.runTurn(doc, notes: 30, answer: "Now this.")
        // Reading further up: the section on screen stays, and so does its text.
        doc.upsertItem(Self.tool("last"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.contentView.bounds.minY - 60))
        scroll.reflectScrolledClipView(scroll.contentView)
        doc.unpinFromBottom()
        let before = try Self.screenY("answer-b0", doc, scroll)
        doc.appendCompleteMessage(id: "next", markdown: "And then this.")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingSection(firstRowID: "answer-b0"))
        #expect(abs(try Self.screenY("answer-b0", doc, scroll) - before) < 1)
        // Back at the end, the next note folds both.
        doc.scrollToBottomAndPin()
        doc.upsertItem(Self.tool("more"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        doc.appendCompleteMessage(id: "third", markdown: "Third.")
        #expect(doc.indexOfItem(id: "work-section-answer-b0") != nil)
        #expect(doc.indexOfItem(id: "work-section-next-b0") != nil)
    }

    @Test @MainActor func aRunningSectionNeverPullsTheNextNoteUp() throws {
        let (scroll, doc) = Self.document(sections: true)
        defer { withExtendedLifetime(scroll) {} }
        Self.runTurn(doc, notes: 30, answer: "Starting the build.")
        doc.upsertItem(Self.tool("slow", running: true), reveal: false)
        doc.appendCompleteMessage(id: "next", markdown: "Meanwhile, the docs.")
        doc.layoutSubtreeIfNeeded()
        let before = try Self.screenY("next-b0", doc, scroll)
        doc.upsertItem(Self.tool("slow"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingSection(firstRowID: "answer-b0"))
        #expect(abs(try Self.screenY("next-b0", doc, scroll) - before) < 1)
    }

    /// The user's own words, and an error, stay where they are when the section above could fold.
    @Test @MainActor func nothingBelowASectionMovesUp() throws {
        for row in [Self.prompt("steer", "Also check the docs.", main: false),
                    TranscriptItem(id: "err", payload: .note(text: "Rate limited", tone: .error))] {
            let (scroll, doc) = Self.document(sections: true)
            defer { withExtendedLifetime(scroll) {} }
            Self.runTurn(doc, notes: 1, answer: "Now this.")
            doc.upsertItem(Self.tool("a"), reveal: false)
            doc.upsertItem(row, reveal: false)
            doc.layoutSubtreeIfNeeded()
            let before = try Self.screenY(row.id, doc, scroll)
            doc.appendCompleteMessage(id: "next", markdown: "On it.")
            doc.layoutSubtreeIfNeeded()
            #expect(doc.folding.isHoldingSection(firstRowID: "answer-b0"))
            #expect(try Self.screenY(row.id, doc, scroll) == before)
        }
    }

    @Test @MainActor func finishingATurnNeverUnfoldsItsSections() {
        let (scroll, doc) = Self.document(sections: true)
        defer { withExtendedLifetime(scroll) {} }
        Self.runTurn(doc, notes: 3, answer: "Done.")
        let shown = doc.items.map(\.id)
        #expect(shown.contains("work-section-note2-b0"))
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.items.map(\.id) == shown)
    }

    @Test @MainActor func otherDisplaySettingsNeverFoldWhatIsOnScreen() throws {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        Self.runTurn(doc, notes: 2, answer: "Done.")
        doc.finishStreamingTurn(status: .complete)
        doc.demoteNotes = true
        doc.demoteNotes = false
        doc.setShowThinking(!doc.showThinking, animate: false)
        #expect(doc.indexOfItem(id: "note0-b0") != nil)
        // The setting itself takes effect at once, both ways.
        doc.foldsFinishedWork = false
        doc.foldsFinishedWork = true
        #expect(doc.indexOfItem(id: "note0-b0") == nil)
        doc.foldsFinishedWork = false
        #expect(doc.indexOfItem(id: "note0-b0") != nil)
    }

    @Test @MainActor func workOnScreenWaitsUntilTheReaderHasPassedIt() async throws {
        let (scroll, doc) = Self.document()
        Self.runTurn(doc, notes: 2, answer: "Done.")
        let turnID = try #require(TurnWork.latestTurnID(in: doc.items))
        let before = try Self.screenY("answer-b0", doc, scroll)
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingTurn(turnID))
        #expect(doc.indexOfItem(id: "note0-b0") != nil)
        #expect(try Self.screenY("answer-b0", doc, scroll) == before)

        // The next turn pushes it out of view, and the check after that layout folds it.
        doc.beginStreamingTurn(prompt: "Next")
        doc.appendCompleteMessage(
            id: "next", markdown: (0..<60).map { "Paragraph \($0) of a long reply." }.joined(separator: "\n\n"))
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        let last = try #require(doc.items.last).id
        let lastY = try Self.screenY(last, doc, scroll)
        for _ in 0..<40 where doc.folding.isHoldingTurn(turnID) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!doc.folding.isHoldingTurn(turnID))
        #expect(doc.indexOfItem(id: TurnWork.idPrefix + turnID) != nil)
        #expect(abs(try Self.screenY(last, doc, scroll) - lastY) < 1)
    }

    @Test @MainActor func workAboveTheScreenFoldsAtTurnEndWithoutMovingTheAnswer() throws {
        let (scroll, doc) = Self.document()
        let answer = (0..<40).map { "Paragraph \($0) of the answer." }.joined(separator: "\n\n")
        Self.runTurn(doc, notes: 30, answer: answer)
        let turnID = try #require(TurnWork.latestTurnID(in: doc.items))
        // Read from inside the answer, all of the work above the viewport.
        let start = try #require(doc.indexOfItem(id: "answer-b0"))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.entries[start].yOffset + 30))
        scroll.reflectScrolledClipView(scroll.contentView)
        doc.layoutSubtreeIfNeeded()
        let before = try Self.screenY("answer-b0", doc, scroll)
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: TurnWork.idPrefix + turnID) != nil)
        #expect(doc.indexOfItem(id: "note0-b0") == nil)
        #expect(abs(try Self.screenY("answer-b0", doc, scroll) - before) < 1)
    }

    /// Runs a turn holding `rows`, ends it, then scrolls to the end of a long next reply.
    @MainActor private static func scrollPast(
        _ rows: [TranscriptItem], in doc: TranscriptDocumentView,
        beforeLeaving: (String) throws -> Void = { _ in }
    ) async throws -> String {
        runTurn(doc, notes: 1, answer: "Done.")
        for row in rows { doc.upsertItem(row, reveal: false) }
        doc.appendCompleteMessage(id: "answer2", markdown: "All done.")
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        let turnID = try #require(TurnWork.latestTurnID(in: doc.items))
        #expect(doc.folding.isHoldingTurn(turnID))
        try beforeLeaving(turnID)
        doc.beginStreamingTurn(prompt: "Next")
        doc.appendCompleteMessage(
            id: "next", markdown: (0..<60).map { "Paragraph \($0) of a long reply." }.joined(separator: "\n\n"))
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        for _ in 0..<20 where doc.folding.isHoldingTurn(turnID) {
            try await Task.sleep(for: .milliseconds(25))
        }
        return turnID
    }

    @Test @MainActor func aLiveEditThatOpenedItselfDoesNotKeepTheTurnOpen() async throws {
        let diff = TranscriptItem(id: "call-e", payload: .diff(DiffPayload(
            callID: "e", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n", added: 1,
            removed: 1, isPreview: false, truncated: false, depth: 0), isExpanded: true), spacingAfter: 5)
        for readerOpened in [false, true] {
            let (scroll, doc) = Self.document()
            defer { withExtendedLifetime(scroll) {} }
            doc.autoExpand = [.edits]
            let turnID = try await Self.scrollPast([diff], in: doc) { _ in
                guard readerOpened else { return }
                doc.toggleExpansionForAccessibility(id: "call-e")
                doc.toggleExpansionForAccessibility(id: "call-e")
            }
            #expect(doc.folding.isHoldingTurn(turnID) == readerOpened)
            let fold = doc.item(withID: TurnWork.idPrefix + turnID)
            if readerOpened { #expect(fold == nil) } else { #expect(Self.group(fold)?.isExpanded == false) }
        }
    }

    @Test @MainActor func anOpenCommandInAListedSectionKeepsTheTurnOpen() async throws {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        let jobs = (0..<6).map { n in
            TranscriptItem(id: "call-j\(n)", payload: .tool(PeekToolCall(
                id: 100 + n, name: "shell", detail: "make \(n)", failed: false, elapsedSeconds: 2,
                command: "make \(n)", output: "built \(n)", isBackgroundJob: true), isExpanded: false), spacingAfter: 5)
        }
        let turnID = try await Self.scrollPast(jobs, in: doc) { _ in
            #expect(doc.indexOfItem(id: "call-j2") != nil)
            doc.toggleExpansionForAccessibility(id: "call-j2")
        }
        #expect(doc.folding.isHoldingTurn(turnID))
        #expect(doc.indexOfItem(id: "call-j2") != nil)
    }

    @Test func journalTimesNameTheTurnsLength() {
        func record(_ kind: String, _ time: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            ["kind": kind, "time": "2026-12-22T\(time).5+00:00", "run_id": "r1"].merging(extra) { $1 }
        }
        let events = HostEventDecoder.decodeJournal([
            record("turn_started", "10:00:00", ["prompt": "Go"]),
            record("Message", "10:00:05", ["markdown": "Looking."]),
            record("Message", "10:03:12", ["markdown": "Done."]),
            record("turn_completed", "10:03:12"),
        ])
        #expect(events.suffix(2) == [.turnElapsed(192), .turnEnded(status: .complete)])
        let prepared = TranscriptEventReducer.prepareHistory(events, preproject: false)
        #expect(Array(prepared.turnElapsed.values) == [192])
        #expect(prepared.turnElapsed.keys.first == prepared.rawItems.first?.id)
    }
}
