import AppKit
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

    @Test func historyUsesTopicAndQuestionAndConsumesEachAnswerOnce() throws {
        let questions = try #require(InlineQuestions.decode(#"{"questions":[{"header":"Mac","question":"Save   it?"},{"header":"Phone","question":"Save it?"}]}"#))
        let mac = AnsweredQuestion(header: "Mac", question: "Save it?", picked: ["No"])
        let phone = AnsweredQuestion(header: "Phone", question: "Save it?", picked: ["Yes"])
        #expect(InlineQuestions.matched([phone, mac], to: questions + [questions[0]]) == [mac, phone, nil])
    }

    // MARK: Answering

    @Test func oneClickAnswersALoneQuestion() async {
        let (draft, sent) = draft([store])
        draft.pick(1)
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ ✓ Postgres"])
        #expect(draft.phase == .sent)
        draft.pick(0)
        #expect(sent.texts.count == 1)
    }

    @Test func aPickAnyAnswerWaitsForTheButton() async {
        let (draft, sent) = draft([store, checks])
        draft.pick(0)
        #expect(draft.step == 1)
        #expect(!draft.canAdvance)
        draft.pick(2)
        draft.pick(0)
        draft.pick(1)
        draft.pick(1)
        #expect(draft.buttonTitle == "Done")
        #expect(sent.texts.isEmpty)
        draft.advance()
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ ✓ SQLite\n\n[Checks] Which checks?\n→ ✓ Lint\n→ ✓ Types"])
    }

    @Test func goingBackToChangeAnAnswerDoesNotLoseTheOthers() async {
        let (draft, sent) = draft([store, checks])
        draft.show(1)
        draft.pick(0)
        #expect(draft.buttonTitle == "Next")
        draft.advance()
        #expect(draft.step == 0)
        // The last open question: answering it sends them all.
        draft.pick(1)
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ ✓ Postgres\n\n[Checks] Which checks?\n→ ✓ Lint"])
    }

    @Test func skippingLeavesItToTheAgent() async {
        let (one, sentOne) = draft([store])
        #expect(one.buttonTitle == "Skip")
        one.pressButton()
        await settle(one)
        #expect(sentOne.texts == ["[Store] Which store?\n→ \(QuestionDraft.skipped)"])

        let (two, sentTwo) = draft([store, checks])
        #expect(two.handle(.skip))
        #expect(two.step == 1)
        #expect(sentTwo.texts.isEmpty)
        two.pick(1)
        // Ticked answers are not thrown away by the skip key.
        #expect(!two.handle(.skip))
        two.pressButton()
        await settle(two)
        #expect(sentTwo.texts == ["[Store] Which store?\n→ \(QuestionDraft.skipped)\n\n[Checks] Which checks?\n→ ✓ Tests"])
    }

    @Test func aSkippedPartCanStillBeAnswered() async {
        let (draft, sent) = draft([store, checks])
        draft.skip()
        draft.show(0)
        draft.pick(0)
        #expect(draft.step == 1)
        draft.skip()
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ ✓ SQLite\n\n[Checks] Which checks?\n→ \(QuestionDraft.skipped)"])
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
        #expect(many.text == "[Checks] Which checks?\n→ ✓ Lint\n→ Docs")
    }

    @Test func aPickOneQuestionCanTakeSeveralAnswers() async {
        let (draft, sent) = draft([store])
        #expect(draft.handle(.several))
        #expect(draft.multiSelect)
        draft.pick(0)
        draft.pick(1)
        draft.type("DuckDB")
        #expect(draft.phase == .answering)
        #expect(sent.texts.isEmpty)
        draft.pressButton()
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ ✓ SQLite\n→ ✓ Postgres\n→ DuckDB"])
        // Too late to change.
        draft.switchMode()
        #expect(draft.multiSelect)
    }

    @Test func goingBackToPickOneNeverDropsAnswers() {
        let (draft, sent) = draft([store, checks])
        draft.switchMode()
        draft.pick(1)
        draft.switchMode()
        #expect(draft.answer.picked == [1])
        draft.switchMode()
        draft.pick(0)
        // The choice belongs to its question, and is still there on coming back to it.
        draft.show(1)
        #expect(!draft.canSwitchMode)
        #expect(!draft.handle(.several))
        draft.show(0)
        #expect(draft.multiSelect)
        #expect(!draft.canSwitchMode)
        #expect(!draft.handle(.several))
        draft.switchMode()
        #expect(draft.multiSelect)
        #expect(draft.answer.picked == [0, 1])
        draft.pick(1)
        draft.type("DuckDB")
        draft.switchMode()
        #expect(draft.multiSelect)
        #expect(draft.answer.picked == [0])
        #expect(draft.answer.typed == "DuckDB")
        draft.type("")
        #expect(draft.handle(.several))
        #expect(!draft.multiSelect)
        #expect(draft.answer.picked == [0])
        #expect(sent.texts.isEmpty)
    }

    /// Fonts leave uneven room above and below their letters, which used to push the answer up.
    @Test func aPickedAnswerIsCenteredInItsPill() throws {
        for family in [nil, Typography.systemProseFamily] {
            for size in [12.0, 16, 21] {
                let typography = TypographySnapshot(
                    style: .sansAndMono, size: size, weight: .regular, codeFamilyAvailable: true, proseFamily: family)
                let pill = AnsweredOptionPillView(frame: .zero)
                let pillSize = pill.configure(
                    label: "Jump to Pcode", maxWidth: 400, typography: typography,
                    theme: .make(background: .black, foreground: .white), isSide: false)
                let field = try #require(pill.subviews.compactMap { $0 as? NSTextField }.first)
                let font = try #require(field.font)
                let capsCenter = field.frame.minY + field.firstBaselineOffsetFromTop - font.capHeight / 2
                #expect(abs(capsCenter - pillSize.height / 2) <= 0.5)
                #expect(field.frame.maxY <= pillSize.height + 2)
            }
        }
    }

    @Test func aFailedSendKeepsTheAnswerAndCanBeRetried() async {
        let (draft, sent) = draft([store], accept: false)
        draft.type("Neither")
        draft.advance()
        await settle(draft)
        #expect(draft.phase == .failed)
        #expect(draft.answer.typed == "Neither")
        #expect(draft.buttonTitle == "Try Again")
        draft.pressButton()
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ Neither", "[Store] Which store?\n→ Neither"])
    }

    @Test func partialSendKeepsTheRequestOpenAndRestoresItsProgress() async throws {
        let watcher = watcher()
        let asked = event("partial", questions: [store, checks, AskedQuestion("Any notes?")])
        let sent = Sent()
        watcher.onSendReply = { _, text, _ in sent.texts.append(text); return true }
        watcher.deliver(asked, isAppActive: true)
        let draft = watcher.draft(for: asked)
        draft.sendPartial()
        #expect(draft.phase == .answering)
        draft.skip()
        draft.pick(1)
        draft.type("  Docs  ")
        #expect(draft.unsentCount == 2)
        #expect(draft.remainingCount == 1)
        draft.sendPartial()
        draft.sendPartial()
        await settle(draft)
        #expect(sent.texts == ["[Store] Which store?\n→ \(QuestionDraft.skipped)\n\n[Checks] Which checks?\n→ ✓ Tests\n→ Docs\n\nStill pending: Any notes?"])
        #expect(AnsweredQuestion.parse(sent.texts.first ?? "")?.count == 2)
        #expect(!watcher.resolvedIDs.contains(asked.id))
        #expect(watcher.panelQuestion?.id == asked.id)
        #expect(watcher.draft(for: asked) === draft)
        #expect(draft.step == 2)
        #expect(draft.unsentCount == 0)
        #expect(draft.phase == .answering)
        let data = try JSONEncoder().encode(try #require(watcher.history.first))
        let restored = try JSONDecoder().decode(SessionAttention.self, from: data)
        let nextWatcher = self.watcher()
        nextWatcher.onSendReply = watcher.onSendReply
        nextWatcher.deliver(restored, isAppActive: true)
        let next = nextWatcher.draft(for: restored)
        #expect(next.sentIndices == [0, 1])
        #expect(next.answers[0].skipped)
        #expect(next.answers[1].picked == [1])
        #expect(next.answers[1].typed == "Docs")
        next.show(0)
        _ = next.handle(.left)
        #expect(next.step == 2)
        next.type("No other notes")
        next.advance()
        await settle(next)
        #expect(sent.texts.count == 2)
        #expect(sent.texts.last == "Any notes?\n→ No other notes")
        #expect(nextWatcher.resolvedIDs.contains(asked.id))
    }

    @Test func failedPartialCanRetryFromAnEmptyStepAndAutoSendTheRest() async {
        let sent = Sent()
        let draft = QuestionDraft([store, checks]) { text in
            sent.texts.append(text)
            return sent.texts.count != 1
        }
        draft.show(1)
        draft.pick(0)
        draft.advance()
        draft.sendPartial()
        await settle(draft)
        #expect(draft.phase == .failed)
        #expect(draft.sentIndices.isEmpty)
        #expect(draft.unsentCount == 1)
        draft.pressButton()
        await settle(draft)
        #expect(draft.sentIndices == [1])
        draft.pick(0)
        await settle(draft)
        #expect(draft.phase == .sent)
        #expect(sent.texts.last == "[Store] Which store?\n→ ✓ SQLite")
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
        #expect(sent.texts == ["[Store] Which store?\n→ ✓ Postgres\n\n[Checks] Which checks?\n→ ✓ Tests"])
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
        watcher.showPanelQuestion(id: "b")
        #expect(watcher.panelQuestion?.id == "b")
        watcher.resolve(sessionID: "s-a")
        #expect(watcher.panelQuestion?.id == "b")
        watcher.showPanelQuestion(id: "gone")
        #expect(watcher.panelQuestion?.id == "b")
        watcher.closeCard(id: "b")
        #expect(watcher.panelQuestion?.id == "c")
        // Once for "b": the others left without being the one on show.
        #expect(watcher.panelDepartures == 1)
        // Put away, not answered.
        #expect(!watcher.resolvedIDs.contains("b"))
    }

    @Test func aQuestionLeftUnansweredInItsSessionComesBackQuietly() {
        let watcher = watcher()
        var viewed = "s-a"
        var sounds = 0
        watcher.playQuestionSound = { sounds += 1 }
        watcher.isViewingSession = { $0 == viewed }
        watcher.deliver(event("a"), isAppActive: true)
        #expect(watcher.panelQuestions.isEmpty)
        viewed = "s-other"
        watcher.viewing(sessionID: "s-other")
        #expect(watcher.panelQuestions.map(\.id) == ["a"])
        #expect(sounds == 0 && watcher.panelArrivals == 0)
        // Back in the session, whose own card shows it.
        viewed = "s-a"
        watcher.viewing(sessionID: "s-a")
        #expect(watcher.panelQuestions.isEmpty)
        // Answered there: nothing left to come back to.
        watcher.resolve(sessionID: "s-a")
        watcher.viewing(sessionID: "s-other")
        #expect(watcher.panelQuestions.isEmpty)
    }

    @Test func aQuestionPutAwayStaysAway() {
        let watcher = watcher()
        watcher.isViewingSession = { _ in false }
        watcher.deliver(event("a"), isAppActive: false)
        watcher.closeCard(id: "a")
        watcher.viewing(sessionID: "s-a")
        watcher.viewing(sessionID: "s-other")
        #expect(watcher.panelQuestions.isEmpty)
    }

    /// Snoozed while its session was in front, then put away when the reminder brought it back.
    @Test func aRemindedQuestionIsForgottenOnceSetDown() {
        let watcher = watcher()
        var viewed = "s-a"
        watcher.isViewingSession = { $0 == viewed }
        let asked = event("a")
        watcher.deliver(asked, isAppActive: true)
        watcher.snooze(asked, minutes: 0)
        viewed = "s-other"
        watcher.viewing(sessionID: "s-other")
        #expect(watcher.panelQuestions.isEmpty)
    }

    @Test func openingTheSessionKeepsTheQuestionForLater() {
        let watcher = watcher()
        watcher.deliver(event("a"), isAppActive: false)
        watcher.open(watcher.panelQuestions[0])
        #expect(watcher.panelQuestions.isEmpty)
        watcher.viewing(sessionID: "s-a")
        #expect(watcher.panelQuestions.isEmpty)
        watcher.viewing(sessionID: "")
        #expect(watcher.panelQuestions.map(\.id) == ["a"])
    }

    // MARK: Folding and the stack

    private func settle(_ disclosure: QuestionDisclosure, at state: QuestionDisclosure.State) async {
        for _ in 0..<400 where disclosure.state != state { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func theMouseOpensItOnlyWhileItRestsThere() async {
        let disclosure = QuestionDisclosure(dwell: .milliseconds(10), linger: .milliseconds(10))
        disclosure.pointer(inside: true)
        #expect(disclosure.state == .line)
        await settle(disclosure, at: .peek)
        #expect(disclosure.state == .peek)
        #expect(!disclosure.keysLive)
        disclosure.pointer(inside: false)
        await settle(disclosure, at: .line)
        #expect(disclosure.state == .line)
    }

    @Test func crossingItOpensNothing() async {
        let disclosure = QuestionDisclosure(dwell: .milliseconds(40), linger: .zero)
        disclosure.pointer(inside: true)
        disclosure.pointer(inside: false)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(disclosure.state == .line)
    }

    @Test func aPressOnTheLineIsNotOvertakenByTheMouseResting() async {
        let disclosure = QuestionDisclosure(dwell: .milliseconds(20), linger: .zero)
        disclosure.pointer(inside: true)
        disclosure.pressed()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(disclosure.state == .line)
        disclosure.hold()
        #expect(disclosure.state == .held)
    }

    @Test func heldOpenItOutlivesTheMouseAndTakesKeys() async {
        let disclosure = QuestionDisclosure(dwell: .milliseconds(5), linger: .zero)
        disclosure.pointer(inside: true)
        disclosure.hold()
        disclosure.pointer(inside: false)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(disclosure.state == .held)
        #expect(disclosure.keysLive)
        disclosure.typing = true
        #expect(!disclosure.keysLive)
        disclosure.fold()
        #expect(disclosure.state == .line)
        #expect(!disclosure.typing)
    }

    @Test func answeringGoesOnToTheNextQuestion() async {
        let watcher = watcher()
        watcher.onSendReply = { _, _, _ in true }
        for id in ["a", "b", "c"] { watcher.deliver(event(id, questions: [store]), isAppActive: false) }
        let draft = watcher.draft(for: watcher.panelQuestions[0])
        draft.pick(0)
        await settle(draft)
        for _ in 0..<400 where watcher.panelDepartures == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(watcher.panelQuestion?.id == "b")
        #expect(watcher.lastDepartureAnswered)
        // Put away, even while it says "Sent", which is not a wish to see the next one.
        let second = watcher.draft(for: watcher.panelQuestions[0])
        second.pick(0)
        await settle(second)
        watcher.closeCard(id: "b")
        #expect(watcher.panelQuestion?.id == "c")
        #expect(!watcher.lastDepartureAnswered)
    }

    @Test func onlyAnOpenCardStaysOpenForTheNextQuestion() async {
        let disclosure = QuestionDisclosure()
        #expect(!disclosure.goOn(answered: true, more: true))
        disclosure.hold()
        disclosure.typing = true
        #expect(!disclosure.goOn(answered: false, more: true))
        #expect(!disclosure.goOn(answered: true, more: false))
        #expect(disclosure.goOn(answered: true, more: true))
        #expect(disclosure.state == .held)
        #expect(disclosure.keysLive)
        // A key already on its way was not meant for the new question.
        #expect(!disclosure.isArmed)
        try? await Task.sleep(for: QuestionPanelView.armDelay + .milliseconds(50))
        #expect(disclosure.isArmed)
    }

    @Test func switchingKeepsEachQuestionsLetterAndDraft() {
        let watcher = watcher()
        for id in ["a", "b", "c"] { watcher.deliver(event(id, questions: [store]), isAppActive: false) }
        let first = watcher.panelQuestions[0]
        watcher.draft(for: first).type("Half an ans")
        #expect(QuestionStack.others(watcher).listed.map(\.key) == ["b", "c"])
        let disclosure = QuestionDisclosure()
        disclosure.hold()
        disclosure.choose("b", in: watcher)
        #expect(watcher.panelQuestion?.id == "b")
        #expect(disclosure.state == .held)
        #expect(watcher.panelDepartures == 0)
        #expect(QuestionStack.others(watcher).listed.map(\.key) == ["a", "c"])
        disclosure.choose("a", in: watcher)
        #expect(watcher.draft(for: watcher.panelQuestion!).answer.typed == "Half an ans")
    }

    @Test func theShortcutPrefersTheQuestionInFront() {
        let shortcut = QuestionShortcut()
        var toggles = 0
        let card = UUID(), button = UUID(), other = UUID()
        shortcut.claim("a", owner: card) { toggles += 1 }
        #expect(shortcut.sessionCard == "a")
        shortcut.press()
        #expect(toggles == 1)
        // A card going away late doesn't take the shortcut from the one that has it now, nor
        // from its own question's button in the editor.
        shortcut.claim("a", owner: button) { toggles += 10 }
        shortcut.release(owner: card)
        shortcut.press()
        #expect(toggles == 11)
        shortcut.claim("b", owner: other) {}
        shortcut.release(owner: button)
        #expect(shortcut.sessionCard == "b")
        shortcut.release(owner: other)
        #expect(shortcut.sessionCard == nil)
    }

    /// A draft in the editor folds a question that arrives, not one the user opens.
    @Test func openingAQuestionIsAskedForOnce() {
        let (draft, _) = self.draft([store])
        #expect(!draft.takeOpenRequest())
        draft.folded = true
        draft.open()
        #expect(!draft.folded)
        #expect(draft.takeOpenRequest())
        #expect(!draft.takeOpenRequest())
    }

    @Test func whatIsViewedFollowsTheWindowInFront() {
        let watcher = watcher()
        var viewed: String? = "s-a"
        watcher.isViewingSession = { $0 == viewed }
        watcher.viewing(sessionID: "s-a")
        #expect(watcher.viewedSessionID == "s-a")
        // Another window going to the back leaves this one in front.
        watcher.stoppedViewing()
        #expect(watcher.viewedSessionID == "s-a")
        viewed = nil
        watcher.stoppedViewing()
        #expect(watcher.viewedSessionID == nil)
    }

    @Test func aLongStackIsCutShort() {
        let watcher = watcher()
        for index in 0..<30 { watcher.deliver(event("q\(index)"), isAppActive: false) }
        let stack = QuestionStack.others(watcher)
        #expect(stack.listed.count == QuestionStack.limit)
        #expect(stack.listed.count + stack.more == 29)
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
        #expect(replies == ["a: [Store] Which store?\n→ ✓ SQLite"])
        #expect(watcher.resolvedIDs == ["a"])
        // It says "Sent" for a moment rather than vanishing under the click.
        #expect(watcher.panelQuestions.map(\.id) == ["a"])
        #expect(watcher.draft(for: asked).phase == .sent)
    }

    @Test func expandedQuestionHidesComposerOnlyWhenEditorIsIdle() {
        #expect(SessionQuestionHost.hidesComposer(
            interactive: true, viewingWorker: false, hasApproval: false,
            questionExpanded: true, keepsEditor: false))
        #expect(!SessionQuestionHost.hidesComposer(
            interactive: true, viewingWorker: false, hasApproval: false,
            questionExpanded: false, keepsEditor: false))
        #expect(!SessionQuestionHost.hidesComposer(
            interactive: true, viewingWorker: false, hasApproval: false,
            questionExpanded: true, keepsEditor: true))
        #expect(!SessionQuestionHost.hidesComposer(
            interactive: false, viewingWorker: false, hasApproval: false,
            questionExpanded: true, keepsEditor: false))
        #expect(!SessionQuestionHost.hidesComposer(
            interactive: true, viewingWorker: true, hasApproval: false,
            questionExpanded: true, keepsEditor: false))
        #expect(!SessionQuestionHost.hidesComposer(
            interactive: true, viewingWorker: false, hasApproval: true,
            questionExpanded: true, keepsEditor: false))
    }

    @Test @MainActor func popoverShortcutRevealsComposerHiddenByQuestionAndRespectsKeys() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let peekID = UUID()
        let mainID = UUID()
        var folded = false
        session.questionCover.setRevealer(id: mainID) {
            folded = true
            return true
        }
        // Retiring Peek must not wipe main pane's revealer.
        session.questionCover.setRevealer(id: peekID) { true }
        session.questionCover.setRevealer(id: peekID, nil)

        // When a title-bar model pill is mounted, opening the model picker does not fold the question.
        session.modelPillAnchors = 1
        session.openModelPicker()
        #expect(!folded)
        session.dismissModelPopover()
        session.modelPillAnchors = 0

        // When no model pill is mounted, opening the model picker folds the question and defers.
        session.openModelPicker()
        #expect(folded)
        #expect(session.pendingPopover == .model)
        #expect(session.modelPopover == nil)
    }

    @Test @MainActor func focusRoutesToQuestionCatcherWhenEditorIsHidden() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: nil)
        let id = UUID()
        let catcher = NSView()
        var focusedCatcher = false
        session.questionCover.setFocus(id: id, view: catcher) {
            focusedCatcher = true
            return true
        }
        #expect(pane.ownsInput(catcher))
        #expect(pane.ownsFocus(catcher))
        session.focus()
        #expect(focusedCatcher)
        session.questionCover.setFocus(id: id, view: nil, focus: nil)
        #expect(!pane.ownsInput(catcher))
    }
}
