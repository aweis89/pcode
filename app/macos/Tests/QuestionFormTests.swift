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
