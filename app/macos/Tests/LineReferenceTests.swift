import AppKit
import Testing
@testable import Pcode

/// Lines named in a prompt with ⌘L, drawn as pills and code over the words that stay in its text.
@MainActor struct LineReferenceTests {
    private let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lines-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! (1...30).map { "    line \($0)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent("a.py"), atomically: true, encoding: .utf8)
        return folder
    }()

    private func reference(_ path: String, _ lines: ClosedRange<Int>) -> LineReference {
        LineReference(path: path, lines: lines)
    }

    private func reference(_ lines: ClosedRange<Int>) -> LineReference { reference("a.py", lines) }

    private func session(_ text: String = "") -> ComposerSession {
        let session = ComposerSession(
            directory: folder.path, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef",
            history: PromptHistory())
        _ = session.editor  // Made on first use, as when the pane shows it.
        if !text.isEmpty { session.replaceText(with: text) }
        return session
    }

    @Test func whatIsWrittenIsReadBack() {
        for reference in [reference(3...3), reference("src/a.py", 4...9), reference("my files/a.py", 4...9)] {
            #expect(LineReference.mentions(in: "see \(reference.text), ok").map(\.reference) == [reference])
        }
        #expect(LineReference.mentions(in: "(@a.py:L9-4) @b.py:L2").map(\.reference)
            == [reference(4...9), reference("b.py", 2...2)])
        for text in ["me@a.py:L3", "@a.py", "@a.py:3", "@a.py:L0", "@a.py:L3-", "> @a.py:L3", "```\n@a.py:L3\n```"] {
            #expect(LineReference.mentions(in: text).isEmpty, "\(text)")
        }
    }

    @Test func aSnippetHasTheLinesAndACoupleAroundThem() throws {
        func rows(_ lines: ClosedRange<Int>) throws -> [LineSnippet.Row] {
            try #require(LineSnippet(reference(lines), in: folder.path)).rows
        }
        let one = try rows(10...10)
        #expect(one.map(\.number) == [8, 9, 10, 11, 12])
        #expect(one.map(\.isReferenced) == [false, false, true, false, false])
        #expect(one[0].text == "line 8", "the indent they share is left out")
        #expect(try rows(1...4).map(\.number) == [1, 2, 3, 4, 5])
        let long = try rows(5...20)
        #expect(long.map(\.number) == [4, 5, 6, 7, 8, nil, 20, 21])
        #expect(long[5].text == "11 more lines")
        let spaced = LineSnippet(4...4, of: "a\nb\n\nc\n\n\nd\n")
        #expect(spaced?.rows.map(\.number) == [1, 2, 4, 7], "blank lines around it are skipped")
        #expect(LineSnippet(reference(40...41), in: folder.path) == nil)
        #expect(LineSnippet(reference("gone.py", 1...1), in: folder.path) == nil)
        #expect(LineSnippet(reference(".", 1...1), in: folder.path) == nil)
    }

    @Test func aDiffKeepsItsRemovedLines() throws {
        func line(_ kind: DiffLine.Kind, _ old: Int?, _ new: Int?, _ text: String) -> DiffLine {
            DiffLine(id: text, kind: kind, oldLineNumber: old, newLineNumber: new, text: text)
        }
        let diff = FileDiff(path: "a.py", hunks: [DiffHunk(
            id: "h", header: "", oldStart: 1, oldCount: 3, newStart: 1, newCount: 3, lines: [
                line(.context, 1, 1, "a"), line(.deleted, 2, nil, "old"), line(.added, nil, 2, "new"),
                line(.context, 3, 3, "b"),
            ])])
        let snippet = try #require(LineSnippet(DiffSelection(path: "a.py", startLine: 2, endLine: 2), in: diff))
        #expect(snippet.rows.map(\.text) == ["a", "old", "new", "b"])
        #expect(snippet.rows.map(\.kind) == [.plain, .deleted, .added, .plain])
        #expect(snippet.rows.map(\.isReferenced) == [false, true, true, false])
    }

    @Test func aRemovedLineIsMeantOnlyBesideThePickedOnes() throws {
        // Lines 1-9 replaced by as many new ones.
        let lines = (1...9).map { (line: Int) in
            DiffLine(id: "-\(line)", kind: .deleted, oldLineNumber: line, text: "old \(line)")
        } + (1...9).map { (line: Int) in
            DiffLine(id: "+\(line)", kind: .added, newLineNumber: line, text: "new \(line)")
        }
        func hunk(_ lines: [DiffLine]) -> FileDiff {
            FileDiff(path: "gone.py", hunks: [DiffHunk(
                id: "h", header: "", oldStart: 1, oldCount: 9, newStart: 1, newCount: 9, lines: lines)])
        }
        func meant(_ diff: FileDiff) throws -> [String] {
            try #require(LineSnippet(DiffSelection(path: "gone.py", startLine: 5, endLine: 6), in: diff))
                .rows.filter(\.isReferenced).map(\.text)
        }
        #expect(try meant(hunk(lines)) == ["new 5", "new 6"])
        #expect(try meant(hunk(Array(lines.prefix(9)))) == ["old 5", "old 6"])
    }

    @Test func linesOfADeletedFileStillShow() throws {
        let session = session()
        defer { session.stop() }
        let removed = try #require(LineSnippet(around: [.init(number: 2, text: "x", kind: .deleted, isReferenced: true)]))
        session.addLines(reference("gone.py", 2...2), snippet: removed)
        #expect(session.draftLines.map(\.snippet) == [removed])
    }

    @Test func sendingTheSameWordsAgainLeavesTheEarlierMessage() throws {
        let prompt = "why @a.py:L3 \(UUID().uuidString)"
        func lines(_ text: String) -> ReferencedLines {
            ReferencedLines(
                reference: reference(3...3), snippet: LineSnippet(around: [.init(number: 3, text: text, isReferenced: true)]))
        }
        SentLines.note([lines("old")], with: prompt)
        #expect(SentLines.shown(in: prompt, row: prompt + "1") == [lines("old")])
        SentLines.note([lines("new")], with: prompt)
        #expect(SentLines.shown(in: prompt, row: prompt + "2") == [lines("new")])
        #expect(SentLines.shown(in: prompt, row: prompt + "1") == [lines("old")])
    }

    @Test func addingLinesNamesThemAndShowsTheirCode() throws {
        let session = session("why")
        defer { session.stop() }
        session.addLines(reference(3...4), snippet: nil)
        #expect(session.editor.textView.string == "why @a.py:L3-L4 ")
        #expect(session.draftLines.map(\.reference) == [reference(3...4)])
        #expect(session.draftLines.first?.snippet?.rows.isEmpty == false)

        // Picked in a diff, it shows what the diff did.
        let picked = try #require(LineSnippet(around: [.init(number: 3, text: "gone", kind: .deleted, isReferenced: true)]))
        session.addLines(reference(3...4), snippet: picked)
        #expect(session.draftLines.map(\.snippet) == [picked], "named twice, shown once")

        session.removeDraftLines(reference(3...4))
        #expect(session.editor.textView.string == "why ")
        #expect(session.draftLines.isEmpty)
    }

    @Test func aPillIsOneThingButDigitsStillExtendIt() {
        let session = session("@a.py:L3")
        defer { session.stop() }
        let view = session.editor.textView
        view.setSelectedRange(NSRange(location: 8, length: 0))
        view.insertText("0", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.string == "@a.py:L30")
        view.insertText("is", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.string == "@a.py:L30 is")
        view.setSelectedRange(NSRange(location: 9, length: 0))
        view.deleteBackward(nil)
        #expect(view.string == " is")
        // A file that is not there stays as typed.
        session.replaceText(with: "@gone.py:L3")
        #expect(view.lines.isEmpty && session.draftLines.isEmpty)
    }

    @Test func wordsAloneNameTheLinesShortly() throws {
        #expect(PromptImages.displayText("why @src/a.py:L3-L4 and @b.py:L2?") == "why a.py:3–4 and b.py:2?")
        let quote = try #require(ComposerQuote(text: "so", origin: .reply, turnPrompt: "why @src/a.py:L3?"))
        #expect(quote.label == "From the reply to: why a.py:3?")
        #expect(ComposerQuote.prompt("ok", about: [quote]).contains("@src/a.py:L3"), "the model reads the words")
    }

    @Test func aSentPromptKeepsTheCodeItWasAbout() throws {
        let session = session()
        defer { session.stop() }
        session.addLines(reference(10...10), snippet: nil)
        session.addQuote(try #require(ComposerQuote(text: "see @a.py:L1", origin: .reply)))
        let id = UUID().uuidString
        session.insert("why? \(id)")
        session.submitCurrentDraft()
        guard case .submit(let sent, _) = try #require(session.outbox.last) else {
            Issue.record("not a prompt")
            return
        }
        #expect(sent.hasPrefix("@a.py:L10 why?"), "the model reads the words")
        #expect(session.draftLines.isEmpty)
        try FileManager.default.removeItem(at: folder)

        let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 900)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.pathLinkBaseDirectoriesProvider = { ["/work"] }
        var opened: [String] = []
        doc.onInspectFile = { path, start, end in opened.append("\(path) \(start ?? 0) \(end ?? 0)") }
        doc.setItems([
            TranscriptItem(id: "p", payload: .prompt(label: "", text: sent, isSide: false)),
        ], pinToBottom: true)
        let row = try #require(doc.mountedRow(forItemID: "p") as? PromptRowView)
        let shown = try #require(row.textView.textContentStorage.attributedString?.string)
        #expect(shown == "a.py:10 why? \(id)")
        let quoted = try #require(row.quoteStack.quoteViews.first?.bodyView.textContentStorage.attributedString?.string)
        #expect(quoted == "see @a.py:L1")
        #expect(row.quoteStack.frame.maxY < row.textView.frame.minY)

        let card = try #require(row.lineCards.cards.first)
        #expect(row.lineCards.cards.count == 1)
        #expect(row.frame.height > card.frame.height)
        // The document gives clicks inside a row to a control only.
        let middle = card.convert(CGPoint(x: card.bounds.midX, y: card.bounds.midY), to: doc.superview)
        #expect(doc.hitTest(middle) === card)
        _ = card.accessibilityPerformPress()
        #expect(opened == ["/work/a.py 10 10"])
    }
}
