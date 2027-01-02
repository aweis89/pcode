import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// How the question's cards take up room.
@MainActor
struct QuestionFormTests {
    private let one = AskedQuestion(
        "Which store should it use?", header: "Store",
        options: [.init("SQLite", detail: "One file, nothing to run", recommended: true), .init("Postgres")])
    private let two = AskedQuestion("Who sees it?", options: [.init("Me"), .init("Everyone")])

    private func height(_ view: some View, width: CGFloat = 500) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private func form(_ draft: QuestionDraft) -> QuestionForm {
        QuestionForm(draft: draft, maxAnswersHeight: .infinity, fold: .init {})
    }

    /// The controls change as answers are picked, and the transcript below must not move for it.
    @Test func pickingSeveralKeepsTheHeight() {
        let draft = QuestionDraft([one]) { _ in true }
        let before = height(form(draft))
        draft.switchMode()
        #expect(height(form(draft)) == before)
        draft.pick(0)
        draft.pick(1)
        #expect(height(form(draft)) == before)
    }

    @Test func panelKeepsContextAboveTheChoicesAndControlsInPlace() {
        let draft = QuestionDraft([one]) { _ in true }
        func panelHeight(_ context: String?) -> CGFloat {
            height(QuestionForm(draft: draft, presentation: .panel(context: context)),
                   width: QuestionPanel.width - 2 * (QuestionPanelView.textInset - QuestionMetrics.inset))
        }
        let context = "Choose storage for the local cache."
        let before = panelHeight(context)
        #expect(before > panelHeight(nil))
        draft.switchMode()
        draft.pick(0)
        #expect(panelHeight(context) == before)
    }

    @Test func aFoldedQuestionIsOneLineAndOnlyWhereItCanFold() {
        let draft = QuestionDraft([one, two]) { _ in true }
        draft.folded = true
        #expect(height(form(draft)) == 28)
        #expect(height(QuestionForm(draft: draft, maxAnswersHeight: .infinity)) > 100)
    }

    /// Right from the first layout, or a card would open nearly empty.
    @Test func answersScrollOnlyPastTheirLimit() {
        let draft = QuestionDraft([one]) { _ in true }
        func limited(_ limit: CGFloat) -> CGFloat { height(QuestionForm(draft: draft, maxAnswersHeight: limit)) }
        #expect(limited(1000) == limited(.infinity))
        #expect(limited(60) < limited(1000))
    }

    /// Skip and Done stay in view below the answers, however little room those get.
    @Test func theWayOnIsNotScrolledAway() throws {
        let draft = QuestionDraft([one]) { _ in true }
        try shown(QuestionForm(draft: draft, maxAnswersHeight: 60), width: 480) { host in
            let scroll = try #require(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
            let field = try #require(descendants(of: host).compactMap { $0 as? NSTextField }.first { $0.isEditable })
            #expect(scroll.frame.height <= 60)
            #expect(!field.isDescendant(of: scroll))
        }
    }

    /// Answers go out and fail by themselves, which must not move what is below the card.
    @Test func sendingAndFailingKeepTheHeight() async {
        for questions in [[one], [one, two]] {
            let draft = QuestionDraft(questions) { _ in false }
            draft.type("Neither")
            let before = height(form(draft))
            draft.sendPartial()
            #expect(draft.phase == .sending)
            #expect(height(form(draft)) == before)
            for _ in 0..<200 where draft.phase == .sending { await Task.yield() }
            #expect(draft.phase == .failed)
            #expect(height(form(draft)) == before)
        }
    }

    /// Or the rest of the words would be taken as keys that answer the question.
    @Test(arguments: [300, 360, 400, 480] as [CGFloat])
    func aLongAnswerKeepsTheCursor(width: CGFloat) throws {
        let draft = QuestionDraft([one]) { _ in true }
        try shown(QuestionForm(draft: draft), width: width) { host in
            let field = try #require(descendants(of: host).compactMap { $0 as? NSTextField }.first { $0.isEditable })
            let window = try #require(host.window)
            #expect(window.makeFirstResponder(field))
            let editor = try #require(window.firstResponder as? NSTextView)
            for _ in 0..<12 {
                editor.insertText("some words ", replacementRange: editor.selectedRange())
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                #expect(window.firstResponder === editor)
                #expect(field.window === window)
            }
            #expect(draft.answer.typed.count == 132)
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func shown(_ view: some View, width: CGFloat, _ check: (NSView) throws -> Void) throws {
        let host = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        try check(host)
    }

    @Test func otherQuestionsWaitAsALineEach() {
        let alone = height(form(QuestionDraft([one]) { _ in true }))
        let both = height(form(QuestionDraft([one, two]) { _ in true }))
        #expect(both > alone + 20)
        #expect(both < alone + 60)
    }

    /// Too narrow for the field and its buttons side by side, they go below it.
    @Test func aNarrowPaneWrapsTheControls() {
        let options = AskedQuestion("Which?", options: [.init("A"), .init("B")])
        let draft = QuestionDraft([options]) { _ in true }
        #expect(height(form(draft), width: 260) > height(form(draft)) + 20)
    }

    @Test func anAnsweredQuestionIsOneLineUntilOpened() {
        let answer = AnsweredQuestion(header: "Store", question: one.question, picked: ["SQLite"])
        let long = AskedQuestion(String(repeating: "Which store should it use? ", count: 12))
        let line = height(QuestionAnswerLine(question: long.question, answer: answer))
        #expect(line < 24)
        #expect(height(QuestionAnswerLine(question: long.question, answer: answer, expanded: true)) > line + 30)
    }
}
