import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// The commands and thoughts between two messages fold into one row, and what the model wrote
/// never does. A short last word doesn't take the heading from the write-up it signs off.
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

    private static func thought(_ id: String) -> TranscriptItem {
        TranscriptItem(id: "thought-\(id)", payload: .thinking(.init(text: "Checking the parser before anything else.")))
    }

    private static func saved(_ id: String) -> TranscriptItem {
        TranscriptItem(id: "info-\(id)", payload: .note(text: "Saved", tone: .info))
    }

    /// A call and a passing note: a stretch of work that isn't one row already.
    private static func work(_ id: String, running: Bool = false) -> [TranscriptItem] {
        [saved(id), tool(id, running: running)]
    }

    private static func folded(_ n: String) -> [String] {
        ["p\(n)", "m\(n)-note-b0", "work-section-m\(n)-note-b0", "m\(n)-note2-b0", "work-section-m\(n)-note2-b0",
         "m\(n)-answer-b0"]
    }

    private static func finishedTurn(_ n: String) -> [TranscriptItem] {
        [prompt("p\(n)"), prose("m\(n)-note", "Looking first."), saved("\(n)"), tool("\(n)a"), tool("\(n)b"),
         prose("m\(n)-note2", "Now the edit."), saved("\(n)x"), tool("\(n)c", name: "edit_file"),
         prose("m\(n)-answer", "Done.", answer: true)]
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

    @Test func aFinishedTurnFoldsItsWorkAndKeepsItsMessages() throws {
        let projection = Self.project(Self.finishedTurn("1"), elapsed: ["p1": 192])
        #expect(projection.items.map(\.id) == Self.folded("1"))
        #expect(Self.group(projection.items[2])?.plainSummaryText == "2 tools")
        // The turn's time goes on its last row.
        #expect(Self.group(projection.items[4])?.plainSummaryText == "1 tool · 1 edit · 3m 12s in total")
        #expect(projection.groupIDByRawItemID["call-1a"] == "work-section-m1-note-b0")
        #expect(projection.groupIDByRawItemID["m1-note-b0"] == nil)
    }

    @Test func aTurnWithOneStretchOfWorkSaysHowLongItTook() throws {
        let thought = [Self.prompt("p"), Self.thought("t"), Self.tool("a"), Self.tool("b"),
                       Self.prose("m", "Done.", answer: true)]
        let projection = Self.project(thought, elapsed: ["p": 192])
        #expect(projection.items.map(\.id) == ["p", "turn-work-p", "m-b0"])
        #expect(Self.group(projection.items[1])?.plainSummaryText == "Worked for 3m 12s · 2 tools")
        // Calls that are one row already only get the words, and open as they did.
        let calls = thought.filter { $0.kind != .thinking }
        let lone = Self.project(calls, elapsed: ["p": 192]).items
        #expect(lone.map(\.id) == ["p", "tool-group-call-a", "m-b0"])
        #expect(Self.group(lone[1])?.plainSummaryText == "Worked for 3m 12s · 2 tools")
        // The gap above the answer stays as it was when the answer landed.
        #expect(lone[1].spacingAfter == Self.project(calls, itemized: ["p"]).items[1].spacingAfter)
        let open = Self.project(calls, expanded: ["tool-group-call-a"]).items
        #expect(open.map(\.id) == ["p", "tool-group-call-a", "call-a", "call-b", "m-b0"])
    }

    @Test func expandingShowsTheWorkAsItWas() {
        let rows = Self.finishedTurn("1")
        let itemized = Self.project(rows, itemized: ["p1"])
        #expect(!itemized.items.contains { $0.id.hasPrefix(WorkSection.idPrefix) })
        let id = "work-section-m1-note-b0"
        let open = Self.project(rows, expanded: [id])
        #expect(open.items.prefix(5).map(\.id)
            == ["p1", "m1-note-b0", id, "info-1", "tool-group-call-1a"])
        #expect(open.groupIDByRawItemID["info-1"] == nil)
    }

    @Test func unfinishedTurnsAndMessagesStay() {
        let unfinished = Self.finishedTurn("1").dropLast() + [Self.prose("m1-answer", "Done.")]
        #expect(Self.project(Array(unfinished)).items.allSatisfy { !$0.id.hasPrefix(WorkSection.idPrefix) })
        let running = [Self.prompt("p"), Self.prose("n", "Go."), Self.thought("t"), Self.tool("a", running: true),
                       Self.prose("m", "Done.", answer: true)]
        #expect(Self.project(running).items.map(\.id) == running.map(\.id))
        let talk = [Self.prompt("p"), Self.prose("a", "One."), Self.prose("b", "Two.", answer: true)]
        #expect(Self.project(talk).items.map(\.id) == talk.map(\.id))
    }

    @Test func questionsWarningsAndErrorsSplitAStretch() {
        let error = TranscriptItem(id: "err", payload: .note(text: "Rate limited", tone: .error))
        let rows = [Self.prompt("p"), Self.prose("n", "Go."), Self.thought("1"), Self.tool("a"), error,
                    Self.thought("2"), Self.tool("b"), Self.prompt("steer", "Why?", main: false),
                    Self.thought("3"), Self.tool("c"), Self.prose("m", "Done.", answer: true)]
        #expect(Self.project(rows).items.map(\.id) == [
            "p", "n-b0", "work-section-n-b0", "err", "work-section-n-b0#2", "steer", "work-section-n-b0#3", "m-b0",
        ])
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
        check(18)
        inputs.itemizedTurnIDs = ["p1"]
        check(rows.count)
        inputs.itemizedTurnIDs = []
        inputs.expandedGroupIDs = ["work-section-m2-note-b0"]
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
        prompt("p"), tool("0"), prose("n1", "The **601** tests pass."), thought("1"), tool("a"), tool("b", failed: true),
        prose("n2", "Now the edit."), thought("2"), tool("c", name: "edit_file"),
    ]

    @Test func workTheTurnMovedOnFromFoldsUnderItsNote() throws {
        let projection = Self.projectSections(Self.runningTurn)
        #expect(projection.items.map(\.id)
            == ["p", "call-0", "n1-b0", "work-section-n1-b0", "n2-b0", "thought-2", "call-c"])
        let section = try #require(Self.group(projection.items[3]))
        #expect(section.plainSummaryText == "2 tools · 1 failed")
        for id in ["thought-1", "call-a", "call-b"] {
            #expect(projection.groupIDByRawItemID[id] == "work-section-n1-b0")
        }
        // The last one folds only once something is about to follow it.
        let closed = Self.projectSections(Self.runningTurn, closed: ["work-section-n2-b0"])
        #expect(closed.items.map(\.id)
            == ["p", "call-0", "n1-b0", "work-section-n1-b0", "n2-b0", "work-section-n2-b0"])
        // Open, its rows follow it as they were.
        let open = Self.projectSections(Self.runningTurn, expanded: ["work-section-n1-b0"])
        #expect(open.items.filter { $0.id != "work-section-n1-b0" } == Self.project(Self.runningTurn).items)
        #expect(Self.projectSections(Self.runningTurn, held: ["work-section-n1-b0"]).items
            == Self.project(Self.runningTurn).items)
    }

    @Test func workInUseWaitsAndNoMessageIsTakenAlong() {
        let next = [Self.prose("n2", "Next."), Self.tool("z")]
        func ids(_ rows: [TranscriptItem]) -> [String] { Self.projectSections(rows + next).items.map(\.id) }
        let running = [Self.prompt("p"), Self.prose("n1", "Go."), Self.thought("t"), Self.tool("a", running: true)]
        #expect(ids(running) == (running + next).map(\.id))
        #expect(ids([Self.prompt("p"), Self.prose("n1", Self.writeUp), Self.thought("t"), Self.tool("a")])
            == ["p", "n1-b0", "work-section-n1-b0", "n2-b0", "call-z"])
        let error = TranscriptItem(id: "err", payload: .note(text: "Rate limited", tone: .error))
        #expect(ids([Self.prompt("p"), Self.prose("n1", "Go."), Self.thought("t"), Self.tool("a"), error])
            == ["p", "n1-b0", "work-section-n1-b0", "err", "n2-b0", "call-z"])
    }

    @Test func endingATurnChangesNoRow() {
        let rows = Self.finishedTurn("1")
        let live = Array(rows.dropLast()) + [Self.prose("m1-answer", "Done.")]
        #expect(Self.projectSections(live).items.map(\.id) == Self.folded("1"))
        #expect(Self.projectSections(rows).items.map(\.id) == Self.folded("1"))
        #expect(Self.projectSections(live).items.map(\.spacingAfter).dropLast()
            == Self.projectSections(rows).items.map(\.spacingAfter).dropLast())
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
        inputs.expandedGroupIDs = ["work-section-m1-note-b0"]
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

    // MARK: Muted notes

    private struct NoteCase: Decodable {
        struct Step: Decodable {
            var say: Int?
            var tell: Int?
            var table: Int?
            var think: Int?
            var steer: Int?
            var wake: Int?
            var ask: Int?
            var call: String?
        }
        let name: String
        let turn: [Step]
        let muted: [Int]
    }

    /// The cases the phone's transcript is held to as well (`tests/test_mobile.py`).
    @Test func shortMessagesOnTheWayAreMuted() throws {
        let repo = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let cases = try JSONDecoder().decode(
            [NoteCase].self, from: Data(contentsOf: repo.appendingPathComponent("tests/data/muted_notes.json")))
        #expect(cases.count > 5)
        for item in cases {
            var rows = [Self.prompt("p")]
            for (index, step) in item.turn.enumerated() {
                let text = String(repeating: "x", count: step.say ?? step.tell ?? step.think ?? step.steer ?? 0)
                let isLast = index == item.turn.count - 1
                if step.say != nil {
                    rows.append(Self.prose("m\(index)", text, answer: isLast))
                } else if step.tell != nil {
                    rows.append(Self.prose("m\(Narration.toUserMarker)\(index)", text))
                } else if step.table != nil {
                    rows.append(Self.prose("m\(index)", "Two kinds:"))
                    rows.append(TranscriptItem(id: "m\(index)-b1", kind: .table, plainText: "Kind"))
                } else if step.think != nil {
                    rows.append(TranscriptItem(id: "thought\(index)", payload: .thinking(.init(text: text))))
                } else if step.steer != nil {
                    rows.append(Self.prompt("s\(index)", text, main: false))
                } else if step.wake != nil {
                    rows.append(Self.prompt("w\(index)", "[j1] make → exit 0 after 3s.", source: "job", main: false))
                } else if step.ask != nil {
                    var call = PeekToolCall(
                        id: index, name: "ask_user", detail: "", failed: false, elapsedSeconds: 1, command: "")
                    call.questions = [AskedQuestion("Which?")]
                    rows.append(TranscriptItem(id: "call-\(index)", payload: .tool(call, isExpanded: false)))
                } else if let name = step.call {
                    rows.append(Self.tool("\(index)", name: name))
                }
            }
            // Folding the work doesn't change which messages are notes.
            for shown in [rows, Self.project(rows).items] {
                let muted = shown.indices.filter { shown[$0].kind == .prose && Narration.isNote(at: $0, in: shown, isRunning: false) }
                    .compactMap { Int(shown[$0].id.dropLast(3).split(separator: "-").last!.filter(\.isNumber)) }
                #expect(muted == item.muted, "\(item.name)")
            }
        }
    }

    @Test func aCallMutesTheLastMessageOnlyWhileTheTurnRuns() {
        let rows = [Self.prompt("p"), Self.prose("m", "Running the tests."), Self.tool("a")]
        #expect(Narration.isNote(at: 1, in: rows, isRunning: true))
        #expect(!Narration.isNote(at: 1, in: rows, isRunning: false))
        // The next turn doesn't make it one either.
        #expect(!Narration.isNote(at: 1, in: rows + [Self.prompt("q")], isRunning: true))
    }

    @Test func mutingChangesOnlyTheColour() throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let typography = TypographySnapshot(style: .sansAndMono, size: 15, weight: .medium, codeFamilyAvailable: false)
        func text(_ theme: TranscriptTheme) -> NSAttributedString {
            TranscriptMarkdown.attributedString(
                forProse: "# One\n\nSee **this** `code` and [a link](https://example.com).",
                typography: typography, theme: theme)
        }
        let plain = text(theme), muted = text(ThinkingCardView.mutedTheme(theme))
        #expect(muted.string == plain.string)
        func alpha(_ text: NSAttributedString, _ word: String) throws -> CGFloat {
            let range = (text.string as NSString).range(of: word)
            return try #require(text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor)
                .alphaComponent
        }
        for word in ["One", "See", "this", "code", "link"] {
            let (before, after) = (try alpha(plain, word), try alpha(muted, word))
            #expect(word == "link" ? after == before : after < before, "\(word)")
        }
        plain.enumerateAttribute(.font, in: NSRange(location: 0, length: plain.length)) { font, range, _ in
            #expect(font as? NSFont == muted.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
        }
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
            for row in work("t\(n)") { doc.upsertItem(row, reveal: false) }
        }
        doc.appendCompleteMessage(id: "answer", markdown: answer)
        doc.layoutSubtreeIfNeeded()
    }

    @Test @MainActor func historyLoadsFolded() {
        let (scroll, doc) = Self.document()
        defer { withExtendedLifetime(scroll) {} }
        doc.setItems(Self.finishedTurn("1") + Self.finishedTurn("2"), pinToBottom: true)
        #expect(doc.items.map(\.id) == Self.folded("1") + Self.folded("2"))
        // Find matches what is on display, so everything unfolds when Find covers everything.
        doc.findScope = .everything
        doc.isFinding = true
        #expect(doc.indexOfItem(id: "info-1") != nil)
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
            for row in Self.work("t\(n)") { doc.upsertItem(row, reveal: false) }
            doc.layoutSubtreeIfNeeded()
            #expect(doc.indexOfItem(id: "call-t\(n)") != nil)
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
        for row in Self.work("last") { doc.upsertItem(row, reveal: false) }
        doc.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.contentView.bounds.minY - 60))
        scroll.reflectScrolledClipView(scroll.contentView)
        doc.unpinFromBottom()
        let before = try Self.screenY("answer-b0", doc, scroll)
        doc.appendCompleteMessage(id: "next", markdown: "And then this.")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingSection(firstRowID: "answer-b0"))
        #expect(abs(try Self.screenY("answer-b0", doc, scroll) - before) < 1)
        // Back at the end, what the next note follows folds where it stands. The stretch above
        // it waits: the note between them stays, and would be pulled up.
        doc.scrollToBottomAndPin()
        for row in Self.work("more") { doc.upsertItem(row, reveal: false) }
        doc.layoutSubtreeIfNeeded()
        doc.appendCompleteMessage(id: "third", markdown: "Third.")
        #expect(doc.folding.isHoldingSection(firstRowID: "answer-b0"))
        #expect(doc.indexOfItem(id: "work-section-next-b0") != nil)
    }

    @Test @MainActor func aRunningSectionNeverPullsTheNextNoteUp() throws {
        let (scroll, doc) = Self.document(sections: true)
        defer { withExtendedLifetime(scroll) {} }
        Self.runTurn(doc, notes: 30, answer: "Starting the build.")
        for row in Self.work("slow", running: true) { doc.upsertItem(row, reveal: false) }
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
            for work in Self.work("a") { doc.upsertItem(work, reveal: false) }
            doc.upsertItem(row, reveal: false)
            doc.layoutSubtreeIfNeeded()
            let before = try Self.screenY(row.id, doc, scroll)
            doc.appendCompleteMessage(id: "next", markdown: "On it.")
            doc.layoutSubtreeIfNeeded()
            #expect(doc.folding.isHoldingSection(firstRowID: "answer-b0"))
            #expect(try Self.screenY(row.id, doc, scroll) == before)
        }
    }

    /// What the user said splits the work under one message, and both parts wait for the reader.
    @Test @MainActor func workSplitByTheUsersMessageNeverPullsTextUp() throws {
        let (scroll, doc) = Self.document(sections: true)
        defer { withExtendedLifetime(scroll) {} }
        Self.runTurn(doc, notes: 30, answer: "Starting the build.")
        for row in Self.work("one") { doc.upsertItem(row, reveal: false) }
        doc.upsertItem(Self.prompt("steer", "Also the docs.", main: false), reveal: false)
        for row in Self.work("slow", running: true) { doc.upsertItem(row, reveal: false) }
        doc.appendCompleteMessage(id: "next", markdown: "Meanwhile, the docs.")
        doc.layoutSubtreeIfNeeded()
        let before = try Self.screenY("next-b0", doc, scroll)
        doc.upsertItem(Self.tool("slow"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "call-slow") != nil)
        #expect(abs(try Self.screenY("next-b0", doc, scroll) - before) < 1)
        // The part at the end folds where it stands as the next message begins.
        for row in Self.work("two") { doc.upsertItem(row, reveal: false) }
        doc.upsertItem(Self.prompt("steer2", "And the changelog.", main: false), reveal: false)
        for row in Self.work("three") { doc.upsertItem(row, reveal: false) }
        doc.layoutSubtreeIfNeeded()
        doc.appendCompleteMessage(id: "last", markdown: "On it.")
        #expect(doc.indexOfItem(id: "work-section-next-b0#2") != nil)
        #expect(doc.indexOfItem(id: "call-two") != nil)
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
        #expect(doc.indexOfItem(id: "call-t0") != nil)
        // The setting itself takes effect at once, both ways.
        doc.foldsFinishedWork = false
        doc.foldsFinishedWork = true
        #expect(doc.indexOfItem(id: "call-t0") == nil)
        doc.foldsFinishedWork = false
        #expect(doc.indexOfItem(id: "call-t0") != nil)
    }

    @Test @MainActor func workOnScreenWaitsUntilTheReaderHasPassedIt() async throws {
        let (scroll, doc) = Self.document()
        Self.runTurn(doc, notes: 2, answer: "Done.")
        let turnID = try #require(TurnWork.latestTurnID(in: doc.items))
        let before = try Self.screenY("answer-b0", doc, scroll)
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingTurn(turnID))
        #expect(doc.indexOfItem(id: "call-t0") != nil)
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
        #expect(doc.indexOfItem(id: "work-section-note0-b0") != nil)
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
        #expect(doc.indexOfItem(id: "work-section-note0-b0") != nil)
        #expect(doc.indexOfItem(id: "call-t0") == nil)
        #expect(abs(try Self.screenY("answer-b0", doc, scroll) - before) < 1)
    }

    /// Runs a turn holding `rows`, ends it, then scrolls to the end of a long next reply.
    @MainActor private static func scrollPast(
        _ rows: [TranscriptItem], in doc: TranscriptDocumentView,
        beforeLeaving: (String) throws -> Void = { _ in }
    ) async throws -> String {
        runTurn(doc, notes: 1, answer: "Done.")
        doc.upsertItem(work("").first!, reveal: false)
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
            let fold = doc.item(withID: "work-section-answer-b0")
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
