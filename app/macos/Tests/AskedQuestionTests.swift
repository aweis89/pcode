import Foundation
import Testing
@testable import Pcode

@MainActor
struct AskedQuestionTests {
    private let store = AskedQuestion(
        "Which store?", header: "Store",
        options: [.init("SQLite", detail: "One file", recommended: true), .init("Postgres")])
    private let checks = AskedQuestion(
        "Which checks?", header: "Checks", options: [.init("Lint"), .init("Tests"), .init("Types")], multiSelect: true)

    private final class Sent { var texts: [String] = [] }

    private func draft(_ questions: [AskedQuestion], accept: Bool = true) -> (QuestionDraft, Sent) {
        let sent = Sent()
        return (QuestionDraft(questions) { text in sent.texts.append(text); return accept }, sent)
    }

    private func settle(_ draft: QuestionDraft) async {
        for _ in 0..<200 where draft.phase == .sending { await Task.yield() }
    }

    private func watcher(panel: Bool = true) -> NotificationWatcher {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(panel, forKey: NotificationSettings.questionPanelKey)
        defaults.set(true, forKey: NotificationSettings.nativeKey)
        let watcher = NotificationWatcher(defaults: defaults)
        watcher.playQuestionSound = {}
        return watcher
    }

    private func event(_ id: String, session: String? = nil, questions: [AskedQuestion] = []) -> SessionAttention {
        SessionAttention(id: id, sessionID: session ?? "s-\(id)", kind: "question", message: "Pick", questions: questions)
    }

    // MARK: Reading what pcode wrote

    @Test func decodesWhatTheToolWrites() throws {
        let json = """
        {"id": "a", "session_id": "s", "kind": "question", "message": "Needs a home", "question": "Which store?",
         "options": ["SQLite", "Postgres"], "questions": [{"question": "Which store?", "header": "Store",
         "options": [{"label": "SQLite", "description": "One file", "recommended": true},
                     {"label": "Postgres", "description": "", "recommended": false}], "multi_select": false}]}
        """
        let event = try JSONDecoder().decode(SessionAttention.self, from: Data(json.utf8))
        #expect(event.asks == [store])
        #expect(event.questionContext == "Needs a home")
    }

    @Test func olderAndUnreadableQuestionsFallBackToTheOneLineFields() throws {
        let json = """
        {"id": "a", "session_id": "s", "kind": "question", "message": "Merge?", "options": ["Yes", "No"],
         "questions": [{"nope": 1}]}
        """
        let event = try JSONDecoder().decode(SessionAttention.self, from: Data(json.utf8))
        #expect(event.asks == [AskedQuestion("Merge?", options: [.init("Yes"), .init("No")])])
        #expect(event.questionContext == nil)
        #expect(SessionAttention(id: "b", sessionID: "s", kind: "blocked", message: "x").asks.isEmpty)
    }

    @Test func aLongQuestionIsNotAlsoItsOwnContext() {
        let long = String(repeating: "Which one? ", count: 40)
        let event = SessionAttention(
            id: "a", sessionID: "s", kind: "question", message: String(long.prefix(300)), questions: [.init(long)])
        #expect(event.questionContext == nil)
    }

    // MARK: Answering

    @Test func oneClickAnswersALoneQuestion() async {
        let (draft, sent) = draft([store])
        draft.pick(1)
        await settle(draft)
        #expect(sent.texts == ["Postgres"])
        #expect(draft.phase == .sent)
        draft.pick(0)
        #expect(sent.texts.count == 1)
    }

    @Test func severalQuestionsStepThroughAndWaitForTheButton() async {
        let (draft, sent) = draft([store, checks])
        draft.pick(0)
        #expect(draft.step == 1)
        #expect(!draft.canAdvance)
        draft.pick(2)
        draft.pick(0)
        draft.pick(1)
        draft.pick(1)
        #expect(!draft.continues)
        #expect(sent.texts.isEmpty)
        draft.advance()
        await settle(draft)
        #expect(sent.texts == ["Which store? → SQLite\nWhich checks? → Lint, Types"])
    }

    @Test func goingBackToChangeAnAnswerDoesNotLoseTheOthers() async {
        let (draft, sent) = draft([store, checks])
        draft.show(1)
        draft.pick(0)
        #expect(draft.continues)
        draft.advance()
        #expect(draft.step == 0)
        // The last open question: answering it stays put, ready to send.
        draft.pick(1)
        #expect(draft.step == 0)
        draft.advance()
        await settle(draft)
        #expect(sent.texts == ["Which store? → Postgres\nWhich checks? → Lint"])
    }

    @Test func typedWordsReplaceAPickButAddToAPickAny() {
        let (one, _) = draft([store, checks])
        one.pick(0)
        one.show(0)
        one.type("DuckDB")
        #expect(one.answer.picked.isEmpty)
        one.pick(1)
        one.show(0)
        #expect(one.answer.typed.isEmpty)
        let (many, _) = draft([checks])
        many.pick(0)
        many.type(" Docs ")
        #expect(many.text == "Lint, Docs")
    }

    @Test func aFailedSendKeepsTheAnswerAndCanBeRetried() async {
        let (draft, sent) = draft([store], accept: false)
        draft.type("Neither")
        draft.advance()
        await settle(draft)
        #expect(draft.phase == .failed)
        #expect(draft.answer.typed == "Neither")
        draft.advance()
        await settle(draft)
        #expect(sent.texts == ["Neither", "Neither"])
    }

    @Test func keysPickMoveAndSend() async {
        let (draft, sent) = draft([store, checks])
        #expect(!draft.handle(.digit(3)))
        #expect(!draft.handle(.digit(0)))
        #expect(draft.handle(.down))
        #expect(draft.handle(.down))
        #expect(draft.handle(.down))
        #expect(draft.highlighted == 1)
        #expect(draft.handle(.enter))
        #expect(draft.step == 1)
        #expect(draft.handle(.digit(2)))
        #expect(draft.handle(.left))
        #expect(draft.step == 0)
        #expect(draft.handle(.enter))
        await settle(draft)
        #expect(sent.texts == ["Which store? → Postgres\nWhich checks? → Tests"])
    }

    // MARK: The floating panel

    @Test func aQuestionGoesToThePanelInsteadOfAToastOrAnAlert() {
        let watcher = watcher()
        var alerts = 0
        watcher.postNative = { _ in alerts += 1 }
        watcher.deliver(event("a"), isAppActive: false)
        watcher.deliver(event("b"), isAppActive: true)
        #expect(watcher.panelQuestions.map(\.id) == ["a", "b"])
        #expect(watcher.panelQuestion?.id == "a")
        #expect(watcher.activeToasts.isEmpty)
        #expect(alerts == 0)
    }

    @Test func withThePanelOffQuestionsUseToastsAndAlerts() {
        let watcher = watcher(panel: false)
        var alerts = 0
        watcher.postNative = { _ in alerts += 1 }
        watcher.deliver(event("a"), isAppActive: false)
        watcher.deliver(event("b"), isAppActive: true)
        #expect(watcher.panelQuestions.isEmpty)
        #expect(watcher.activeToasts.map(\.id) == ["b"])
        #expect(alerts == 1)
    }

    @Test func aQuestionOnScreenInItsSessionStaysOutOfThePanel() {
        let watcher = watcher()
        watcher.isViewingSession = { $0 == "s-a" }
        watcher.deliver(event("a"), isAppActive: true)
        #expect(watcher.panelQuestions.isEmpty)
        // Looking at the session in Pcode doesn't count while another app is in front.
        watcher.deliver(event("a2", session: "s-a"), isAppActive: false)
        #expect(watcher.panelQuestions.map(\.id) == ["a2"])
        watcher.acknowledge(sessionID: "s-a")
        #expect(watcher.panelQuestions.isEmpty)
    }

    @Test func removingAnotherQuestionKeepsTheOneBeingRead() {
        let watcher = watcher()
        for id in ["a", "b", "c"] { watcher.deliver(event(id), isAppActive: false) }
        watcher.stepPanelQuestion(by: 1)
        #expect(watcher.panelQuestion?.id == "b")
        watcher.resolve(sessionID: "s-a")
        #expect(watcher.panelQuestion?.id == "b")
        watcher.stepPanelQuestion(by: 5)
        #expect(watcher.panelQuestion?.id == "b")
        watcher.closeCard(id: "b")
        #expect(watcher.panelQuestion?.id == "c")
        // Once for "b": the others left without being the one on show.
        #expect(watcher.panelDepartures == 1)
        // Put away, not answered.
        #expect(!watcher.resolvedIDs.contains("b"))
    }

    @Test func aNewerQuestionFromTheSameSessionReplacesTheOldOne() {
        let watcher = watcher()
        watcher.deliver(event("old", session: "s"), isAppActive: false)
        watcher.deliver(event("new", session: "s"), isAppActive: false)
        #expect(watcher.panelQuestions.map(\.id) == ["new"])
    }

    @Test func everySurfaceSharesOneDraftAndItsReply() async {
        let watcher = watcher()
        var replies: [String] = []
        watcher.onSendReply = { event, text, _ in replies.append("\(event.id): \(text)"); return true }
        let asked = event("a", questions: [store])
        watcher.deliver(asked, isAppActive: false)
        let draft = watcher.draft(for: asked)
        #expect(watcher.draft(for: asked) === draft)
        draft.pick(0)
        await settle(draft)
        #expect(replies == ["a: SQLite"])
        #expect(watcher.resolvedIDs == ["a"])
        // It says "Sent" for a moment rather than vanishing under the click.
        #expect(watcher.panelQuestions.map(\.id) == ["a"])
        #expect(watcher.draft(for: asked).phase == .sent)
    }
}
