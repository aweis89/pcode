import Foundation
import Testing
@testable import PcodeMobile

struct QuestionTests {
    private static func decode(_ json: String) throws -> ServerMessage {
        try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    private static let storeQuestion = AskedQuestion(
        "Which store should the cache use?",
        header: "Store",
        options: [
            .init("SQLite", detail: "One local file", recommended: true),
            .init("Postgres", detail: "Shared service"),
        ]
    )

    private static let checksQuestion = AskedQuestion(
        "Which checks should run?",
        header: "Checks",
        options: [
            .init("Lint"),
            .init("Tests"),
            .init("Typecheck"),
        ],
        multiSelect: true
    )

    private static let freeTextQuestion = AskedQuestion(
        "What should the branch be named?",
        header: "Branch",
        options: []
    )

    @Test func decodesHelloSessionsAndQuestionMessages() throws {
        #expect(
            try Self.decode(#"{"type": "hello", "version": 2, "questions": true}"#)
                == .hello(version: 2, questions: true)
        )
        #expect(
            try Self.decode(#"{"type": "hello", "version": 2}"#)
                == .hello(version: 2, questions: false)
        )

        let questionJSON = #"""
        {
          "type": "question",
          "session": "s1",
          "question": {
            "id": "q-123",
            "context": "Need your preference before editing.",
            "created_at": "2026-12-29T18:00:00Z",
            "questions": [
              {
                "question": "Which store?",
                "header": "Store",
                "multi_select": false,
                "options": [
                  {"label": "SQLite", "description": "One local file", "recommended": true},
                  {"label": "Postgres", "description": "Shared service", "recommended": false}
                ]
              }
            ]
          }
        }
        """#
        let decoded = try Self.decode(questionJSON)
        guard case .question(let session, let pending) = decoded else {
            Issue.record("Expected .question message, got \(decoded)")
            return
        }
        #expect(session == "s1")
        #expect(pending?.id == "q-123")
        #expect(pending?.partial == false)
        let updated = try Self.decode(questionJSON.replacingOccurrences(
            of: #""id": "q-123""#, with: #""id": "q-123:1", "partial": true"#))
        guard case .question(_, let remaining) = updated else {
            Issue.record("Expected a partial question")
            return
        }
        #expect(remaining?.partial == true)
        #expect(remaining?.id == "q-123:1")
        #expect(pending?.questionContext == "Need your preference before editing.")
        #expect(pending?.summaryHeader == "Store")
        #expect(pending?.summaryQuestion == "Which store?")
        #expect(pending?.questions.first?.options.first?.recommended == true)
        #expect(pending?.questions.first?.options.first?.detail == "One local file")

        let cleared = try Self.decode(#"{"type": "question", "session": "s1", "question": null}"#)
        #expect(cleared == .question(session: "s1", nil))

        let sessionsJSON = #"""
        {
          "type": "sessions",
          "sessions": [
            {
              "id": "s1", "title": "Cache", "project": "pcode", "model": "opus",
              "state": "waiting", "unseen": false, "updated": 100, "group": "needs",
              "question": {
                "id": "q-123", "context": "", "created_at": "",
                "questions": [{"question": "Which store?", "header": "Store", "options": [{"label": "SQLite"}]}]
              }
            },
            {
              "id": "s2", "title": "Legacy", "project": "pcode", "model": "opus",
              "state": "idle", "unseen": false, "updated": 90, "group": "read"
            }
          ]
        }
        """#
        guard case .sessions(let sessions, _) = try Self.decode(sessionsJSON) else {
            Issue.record("Expected .sessions message")
            return
        }
        #expect(sessions[0].question?.id == "q-123")
        #expect(sessions[0].question?.summaryHeader == "Store")
        #expect(sessions[1].question == nil)
    }

    @Test @MainActor func singleSelectDraftFormatsAndSubmitsImmediately() {
        let pending = PendingQuestion(id: "q1", questions: [Self.storeQuestion])
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        draft.pick(0, immediate: true) { submitted.append($0) }
        #expect(draft.hasSubmitted)
        #expect(submitted == ["[Store] Which store should the cache use?\n→ ✓ SQLite"])
    }

    @Test @MainActor func delayedSingleSelectPickCanBeCancelledBeforeSubmit() async {
        let pending = PendingQuestion(id: "q-delay", questions: [Self.storeQuestion])
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        draft.pick(0, immediate: false) { submitted.append($0) }
        #expect(draft.isAdvancing)
        draft.cancelAdvance()
        #expect(!draft.isAdvancing)
        try? await Task.sleep(for: .milliseconds(220))
        #expect(submitted.isEmpty)
        #expect(!draft.hasSubmitted)
    }

    @Test @MainActor func freeTextOnlyQuestionSubmitsTypedProse() {
        let pending = PendingQuestion(id: "q-free", questions: [Self.freeTextQuestion])
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        #expect(draft.buttonTitle == "Skip")
        draft.type("feat/ios-questions")
        #expect(draft.buttonTitle == "Send")
        draft.pressButton { submitted.append($0) }
        #expect(submitted == ["[Branch] What should the branch be named?\n→ feat/ios-questions"])
    }

    @Test @MainActor func multiStepDraftHandlesMultiSelectTypingRevisitAndSkip() {
        let pending = PendingQuestion(
            id: "q2",
            questions: [Self.storeQuestion, Self.checksQuestion]
        )
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        #expect(draft.step == 0)
        #expect(draft.buttonTitle == "Skip")

        draft.pick(1, immediate: true) { submitted.append($0) }
        #expect(draft.step == 1)
        #expect(submitted.isEmpty)
        #expect(draft.answeredCount == 1)

        draft.pick(0, immediate: true) { submitted.append($0) }
        draft.pick(2, immediate: true) { submitted.append($0) }
        draft.type("also smoke test")
        #expect(draft.step == 1)
        #expect(draft.buttonTitle == "Send")

        draft.show(0)
        draft.type("DuckDB")
        #expect(draft.answer.picked.isEmpty)
        #expect(draft.answer.trimmed == "DuckDB")
        #expect(draft.buttonTitle == "Send")

        draft.pressButton { submitted.append($0) }
        #expect(draft.hasSubmitted)
        #expect(submitted == [
            "[Store] Which store should the cache use?\n→ DuckDB\n\n[Checks] Which checks should run?\n→ ✓ Lint\n→ ✓ Typecheck\n→ also smoke test",
        ])
    }

    @Test @MainActor func pickOneQuestionCanTakeSeveralAnswers() {
        let draft = MobileQuestionDraft(PendingQuestion(id: "q-many", questions: [Self.storeQuestion]))
        var submitted: [String] = []

        draft.switchMode()
        draft.pick(0, immediate: true) { submitted.append($0) }
        draft.pick(1, immediate: true) { submitted.append($0) }
        #expect(submitted.isEmpty)
        #expect(!draft.canSwitchMode)
        draft.switchMode()
        #expect(draft.multiSelect)
        #expect(draft.answer.picked == [0, 1])
        #expect(submitted.isEmpty)
        draft.pick(1, immediate: true) { submitted.append($0) }
        #expect(draft.canSwitchMode)
        draft.type("DuckDB")
        #expect(!draft.canSwitchMode)
        draft.type("")
        draft.pick(1, immediate: true) { submitted.append($0) }
        draft.pressButton { submitted.append($0) }
        #expect(submitted == ["[Store] Which store should the cache use?\n→ ✓ SQLite\n→ ✓ Postgres"])
    }

    @Test @MainActor func skipDraftFormatsSkippedText() {
        let pending = PendingQuestion(id: "q3", questions: [Self.storeQuestion])
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        draft.pressButton { submitted.append($0) }
        #expect(draft.hasSubmitted)
        #expect(submitted == ["[Store] Which store should the cache use?\n→ \(AnsweredQuestion.skippedText)"])
    }

    @Test @MainActor func gatewayAnswerDismissSendDraftHostMigrationAndForget() {
        let gateway = Gateway(defaults: UserDefaults(suiteName: "QuestionTests-\(UUID())")!)
        gateway.receive(.hello(version: Gateway.version, questions: true))
        #expect(gateway.hasQuestions)

        let pending = PendingQuestion(id: "q-live", questions: [Self.storeQuestion, Self.checksQuestion])
        // Start with host-only ID before the session gets its saved ID, then migrate host -> session.
        let initial = Session(
            id: "h1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 99, host: "h1",
            group: "needs", question: pending
        )
        gateway.receive(.sessions([initial]))
        let migratedDraft = gateway.questionDraft(for: pending, in: "h1")
        migratedDraft.pick(0, immediate: true) { _ in }
        #expect(migratedDraft.step == 1)

        let listed = Session(
            id: "s1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 100, host: "h1",
            group: "needs", question: pending
        )
        gateway.receive(.sessions([listed]))
        #expect(gateway.questionDraft(for: pending, in: "s1") === migratedDraft)
        #expect(gateway.question(for: "s1")?.id == "q-live")
        #expect(gateway.sessionQuestion(listed)?.id == "q-live")
        #expect(!gateway.isQuestionSettled(listed))

        // Folding helper folds active draft.
        gateway.foldQuestion(in: "s1")
        #expect(migratedDraft.folded)

        // Answering preserves an unrelated composer draft and hides the question optimistically.
        gateway.drafts["s1"] = "Keep my draft"
        gateway.answerQuestion("[Store] Which store?\n→ ✓ SQLite", questionID: "q-live", in: "s1")
        #expect(gateway.drafts["s1"] == "Keep my draft")
        #expect(gateway.question(for: "s1") == nil)
        #expect(gateway.sessionQuestion(listed) == nil)
        #expect(gateway.isQuestionSettled(listed))
        #expect(gateway.outgoing(to: "s1").count == 1)

        // Duplicate answer for the same question ID is ignored.
        gateway.answerQuestion("duplicate", questionID: "q-live", in: "s1")
        #expect(gateway.outgoing(to: "s1").count == 1)

        // Even if a stale sessions poll still includes q-live, it stays hidden.
        gateway.receive(.sessions([listed]))
        #expect(gateway.question(for: "s1") == nil)

        // sendDraft also settles an open question.
        let second = PendingQuestion(id: "q-send", questions: [Self.storeQuestion])
        let listed2 = Session(
            id: "s1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 101, host: "h1",
            group: "needs", question: second
        )
        gateway.receive(.sessions([listed2]))
        #expect(gateway.question(for: "s1")?.id == "q-send")
        gateway.drafts["s1"] = "My normal reply"
        gateway.sendDraft(to: "s1")
        #expect(gateway.question(for: "s1") == nil)

        // Server pushing question: nil on the open transcript clears the question and prunes its draft.
        let third = PendingQuestion(id: "q-remote", questions: [Self.storeQuestion])
        let listed3 = Session(
            id: "s1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 102, host: "h1",
            group: "needs", question: third
        )
        gateway.receive(.sessions([listed3]))
        gateway.open("s1")
        let draft3 = gateway.questionDraft(for: third, in: "s1")
        gateway.receive(.question(session: "s1", nil))
        #expect(gateway.question(for: "s1") == nil)
        // Re-introducing the same question creates a fresh draft because the old one was pruned.
        gateway.receive(.question(session: "s1", third))
        #expect(gateway.questionDraft(for: third, in: "s1") !== draft3)

        // Dismiss while connected hides optimistically.
        gateway.dismissQuestion("q-remote", in: "s1")
        #expect(gateway.question(for: "s1") == nil)

        // forget() clears question capability and cached state cleanly.
        gateway.forget()
        #expect(!gateway.hasQuestions)
        #expect(gateway.question(for: "s1") == nil)
    }

    @Test @MainActor func dismissOfflineDoesNotSilentlyHideQuestion() {
        let gateway = Gateway(defaults: UserDefaults(suiteName: "QuestionTests-\(UUID())")!)
        let pending = PendingQuestion(id: "q-off", questions: [Self.storeQuestion])
        let listed = Session(
            id: "s1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 100, host: "",
            group: "needs", question: pending
        )
        gateway.receive(.sessions([listed]))
        // Disconnected: dismiss refuses instead of silently hiding out of sync with Mac.
        gateway.dismissQuestion("q-off", in: "s1")
        #expect(gateway.question(for: "s1")?.id == "q-off")
        #expect(gateway.problems["s1"] != nil)
    }
}
