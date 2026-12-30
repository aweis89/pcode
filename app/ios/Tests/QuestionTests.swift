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

    @Test func decodesHelloSessionsAndQuestionMessages() throws {
        #expect(
            try Self.decode(#"{"type": "hello", "version": 2, "questions": true}"#)
                == .hello(version: 2, questions: true)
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
            }
          ]
        }
        """#
        guard case .sessions(let sessions) = try Self.decode(sessionsJSON) else {
            Issue.record("Expected .sessions message")
            return
        }
        #expect(sessions.first?.question?.id == "q-123")
        #expect(sessions.first?.question?.summaryHeader == "Store")
    }

    @Test @MainActor func singleSelectDraftFormatsAndSubmitsImmediately() {
        let pending = PendingQuestion(id: "q1", questions: [Self.storeQuestion])
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        draft.pick(0, immediate: true) { submitted.append($0) }
        #expect(draft.hasSubmitted)
        #expect(submitted == ["[Store] Which store should the cache use?\n→ ✓ SQLite"])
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

        // Pick first step -> advances to step 1 without submitting yet.
        draft.pick(1, immediate: true) { submitted.append($0) }
        #expect(draft.step == 1)
        #expect(submitted.isEmpty)
        #expect(draft.answeredCount == 1)

        // Multi-select allows toggling multiple options + custom prose.
        draft.pick(0, immediate: true) { submitted.append($0) }
        draft.pick(2, immediate: true) { submitted.append($0) }
        draft.type("also smoke test")
        #expect(draft.step == 1)
        #expect(draft.buttonTitle == "Send")

        // Revisit step 0 and replace pick with custom text.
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

    @Test @MainActor func skipDraftFormatsSkippedText() {
        let pending = PendingQuestion(id: "q3", questions: [Self.storeQuestion])
        let draft = MobileQuestionDraft(pending)
        var submitted: [String] = []

        draft.pressButton { submitted.append($0) }
        #expect(draft.hasSubmitted)
        #expect(submitted == ["[Store] Which store should the cache use?\n→ \(AnsweredQuestion.skippedText)"])
    }

    @Test @MainActor func gatewayTracksOptimisticAnswerDismissAndDraftMigration() {
        let gateway = Gateway(defaults: UserDefaults(suiteName: "QuestionTests-\(UUID())")!)
        gateway.receive(.hello(version: Gateway.version, questions: true))
        #expect(gateway.hasQuestions)

        let pending = PendingQuestion(id: "q-live", questions: [Self.storeQuestion, Self.checksQuestion])
        let listed = Session(
            id: "s1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 100, host: "h1",
            group: "needs", question: pending
        )
        gateway.receive(.sessions([listed]))

        // Before transcript question sync arrives, falls back to the listed session's question.
        #expect(gateway.question(for: "s1")?.id == "q-live")
        #expect(gateway.sessionQuestion(listed)?.id == "q-live")

        // Draft preserves partial answers and migrates across host->session ID.
        let draft = gateway.questionDraft(for: pending, in: "s1")
        draft.pick(0, immediate: true) { _ in }
        #expect(gateway.questionDraft(for: pending, in: "s1") === draft)
        #expect(draft.step == 1)

        // Answering preserves an unrelated composer draft and hides the question optimistically.
        gateway.drafts["s1"] = "Keep my draft"
        gateway.answerQuestion("[Store] Which store?\n→ ✓ SQLite", questionID: "q-live", in: "s1")
        #expect(gateway.drafts["s1"] == "Keep my draft")
        #expect(gateway.question(for: "s1") == nil)
        #expect(gateway.sessionQuestion(listed) == nil)
        #expect(gateway.outgoing(to: "s1").count == 1)

        // Even if a stale sessions poll still includes q-live, it stays hidden.
        gateway.receive(.sessions([listed]))
        #expect(gateway.question(for: "s1") == nil)

        // Once the server clears q-live and sends a new question, the new one shows cleanly.
        let next = PendingQuestion(id: "q-next", questions: [Self.storeQuestion])
        let updated = Session(
            id: "s1", title: "Cache", project: "pcode", model: "opus",
            state: "waiting", unseen: false, updated: 101, host: "h1",
            group: "needs", question: next
        )
        gateway.receive(.sessions([updated]))
        #expect(gateway.question(for: "s1")?.id == "q-next")

        // Server pushing question: nil on the open transcript clears it immediately (answered on Mac).
        gateway.open("s1")
        gateway.receive(.question(session: "s1", nil))
        #expect(gateway.question(for: "s1") == nil)
    }
}
