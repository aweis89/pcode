import AppKit
import Testing
@testable import Pcode

/// Questions in an answer, which a click quotes above the editor.
@MainActor
struct AnswerQuestionsTests {
    private static let theme = TranscriptTheme.make(background: .black, foreground: .white)

    private func questions(_ markdown: String) -> [String] {
        let text = TranscriptMarkdown.attributedString(forProse: markdown, typography: Typography.shared.snapshot, theme: Self.theme)
        return AnswerQuestions.ranges(in: text).map { (text.string as NSString).substring(with: $0) }
    }

    @Test(arguments: [
        ("It works. Should I merge it? I can also wait.", ["Should I merge it?"]),
        ("Merge now? Or wait for CI?", ["Merge now?", "Or wait for CI?"]),
        ("1. Keep `a.py`?\n2. Drop it.\n3. **Rename it?**", ["Keep a.py?", "Rename it?"]),
        ("Should it return `String?` or throw?", ["Should it return String? or throw?"]),
        ("It returns `String?`. Done.", []),
        ("See https://example.com/a?b=c for more.", []),
        ("It asked \"are you sure?\"", ["It asked “are you sure?”"]),
        ("Is it in https://example.com/a?b=c or not?", ["Is it in https://example.com/a?b=c or not?"]),
        ("完成了。要合并吗？", ["要合并吗？"]),
        ("Ship it?👍 Then we go.", ["Ship it?"]),
        ("???", []),
        ("Use this:\n\n- item\n\n      is this code?\n", []),
        ("No questions here.", []),
    ])
    func sentencesEndingInAQuestionMark(markdown: String, expected: [String]) {
        #expect(questions(markdown) == expected)
    }

    @MainActor private final class Fixture {
        let window: NSWindow
        let scroll: TranscriptScrollView
        var doc: TranscriptDocumentView { scroll.transcriptDocumentView }
        var quotes: [ComposerQuote] = []

        init() {
            scroll = TranscriptScrollView(typography: .shared, theme: AnswerQuestionsTests.theme)
            scroll.frame = CGRect(x: 0, y: 0, width: 680, height: 600)
            window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            doc.foldsFinishedWork = false
            doc.demoteNotes = false
            doc.onAskAbout = { [unowned self] in quotes.append($0) }
            doc.setItems([
                TranscriptItem(id: "p", payload: .prompt(label: "", text: "Fix it?", isSide: false), turnID: "p"),
                TranscriptItem(id: "a", payload: .prose(
                    markdown: "Fixed. Should I merge it?", referenceDefinitions: "", copyMarkdown: nil)),
            ], pinToBottom: false)
            scroll.layoutSubtreeIfNeeded()
        }

        var text: TextKit2BlockView? { doc.mountedRow(forItemID: "a")?.primaryTextView }

        func event(_ type: NSEvent.EventType, _ offset: Int, clicks: Int = 1) throws -> NSEvent {
            let index = try #require(doc.indexOfItem(id: "a"))
            let rect = try #require(doc.characterRects(
                forItemAt: index, localRange: NSRange(location: offset, length: 1)).first)
            return try #require(NSEvent.mouseEvent(
                with: type, location: doc.convert(CGPoint(x: rect.minX + 1, y: rect.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1))
        }

        func click(_ offset: Int, clicks: Int = 1) throws {
            doc.mouseDown(with: try event(.leftMouseDown, offset, clicks: clicks))
            doc.mouseUp(with: try event(.leftMouseUp, offset, clicks: clicks))
        }

        func settle() async { await doc.questionClick?.value }
    }

    @Test func aClickQuotesTheQuestion() async throws {
        let fixture = Fixture()
        try fixture.click(10)
        await fixture.settle()
        let quote = try #require(fixture.quotes.first)
        #expect(quote.text == "Should I merge it?")
        #expect(quote.origin == .reply)
        #expect(quote.turnPrompt == "Fix it?")
    }

    @Test func otherClicksQuoteNothing() async throws {
        let fixture = Fixture()
        // Beside the question.
        try fixture.click(2)
        await fixture.settle()
        // A double click selects the word, and the next click only puts that away.
        try fixture.click(10)
        try fixture.click(10, clicks: 2)
        await fixture.settle()
        #expect(fixture.doc.selectedPlainText() == "Should")
        try fixture.click(10)
        await fixture.settle()
        #expect(fixture.quotes.isEmpty)
        // Nowhere to put a quote.
        fixture.doc.onAskAbout = nil
        #expect(fixture.doc.answerQuestions(at: 1).isEmpty)
    }

    @Test func aQuestionThatChangedOrLostTheKeyboardIsNotQuoted() async throws {
        let fixture = Fixture()
        let index = try #require(fixture.doc.indexOfItem(id: "a"))
        let question = try #require(fixture.doc.answerQuestions(at: index).first)
        try fixture.click(10)
        fixture.doc.upsertItem(TranscriptItem(id: "a", payload: .prose(
            markdown: "All fixed now. Should I merge it?", referenceDefinitions: "", copyMarkdown: nil)))
        fixture.scroll.layoutSubtreeIfNeeded()
        #expect(fixture.text?.questionRanges == [NSRange(location: 15, length: 18)])
        await fixture.settle()
        fixture.doc.ask(about: question)
        #expect(fixture.quotes.isEmpty)

        try fixture.click(20)
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
        fixture.scroll.addSubview(field)
        fixture.window.makeFirstResponder(field)
        await fixture.settle()
        #expect(fixture.quotes.isEmpty)
    }

    @Test func pointingAtAQuestionMarksIt() throws {
        let fixture = Fixture()
        fixture.doc.mouseMoved(with: try fixture.event(.mouseMoved, 10))
        #expect(fixture.text?.hoveredQuestion == NSRange(location: 7, length: 18))
        fixture.doc.mouseMoved(with: try fixture.event(.mouseMoved, 2))
        #expect(fixture.text?.hoveredQuestion == nil)
    }

    @Test func aQuestionGetsALetter() throws {
        let fixture = Fixture()
        let target = try #require(fixture.doc.clickTargets().first { $0.title == "Should I merge it?" })
        target.open()
        #expect(fixture.quotes.map(\.text) == ["Should I merge it?"])
    }
}
