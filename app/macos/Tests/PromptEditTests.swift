import AppKit
import Testing
@testable import Pcode

/// Changing a prompt already sent: the composer's part, before the host hears of it.
@MainActor
struct PromptEditTests {
    private func makeSession() -> ComposerSession {
        ComposerSession(
            directory: "/tmp/prompt-edit-\(UUID())", resumeSessionID: nil,
            launchHostID: "cafe0000", existingHostID: "cafe0000", history: PromptHistory())
    }

    private func texts(_ session: ComposerSession) -> [String] {
        session.outbox.compactMap { item in
            if case .submit(let text, _) = item { text } else { nil }
        }
    }

    @Test func givingUpAnEditBringsTheDraftBack() {
        let session = makeSession()
        defer { session.stop() }
        session.editor.replaceText(with: "half typed")
        session.beginEdit(of: "first prompt", target: .turn(id: "t1"))
        #expect(session.editor.textView.string == "first prompt")
        // Another prompt's pencil: the draft kept is still the user's own.
        session.beginEdit(of: "second prompt", target: .turn(id: "t2"))
        #expect(session.editor.textView.string == "second prompt")
        session.cancelPromptEdit()
        #expect(session.promptEdit == nil)
        #expect(session.editor.textView.string == "half typed")
        #expect(session.outbox.isEmpty)
    }

    @Test func aSentEditLeavesTheDraftAndARefusedOneComesBack() {
        let session = makeSession()
        session.attachForTesting()
        session.editor.replaceText(with: "half typed")
        session.beginEdit(of: "first prompt", target: .turn(id: "t1"))
        session.editor.replaceText(with: "better prompt")
        session.submitCurrentDraft()
        #expect(session.promptEdit == nil)
        #expect(session.editor.textView.string == "half typed")
        #expect(session.outbox.isEmpty, "an edit is not sent as a message of its own")
        session.stop()  // The host never answers.
        #expect(session.promptEdit?.target == .turn(id: "t1"))
        #expect(session.editor.textView.string == "better prompt")
    }

    @Test func anEditWaitsInTheComposerUntilTheHostIsThere() {
        let session = makeSession()
        defer { session.stop() }
        session.beginEdit(of: "first prompt", target: .turn(id: "t1"))
        session.submitCurrentDraft()
        #expect(session.promptEdit != nil)
        #expect(session.editor.textView.string == "first prompt")
    }

    @Test func aWaitingMessageIsTakenBackAndPutBack() {
        let session = makeSession()
        defer { session.stop() }
        session.send(.submit(text: "one", mode: "queue"))
        session.send(.submit(text: "two", mode: "queue"))
        var mode: String?
        session.takeBack("one") { taken, _ in mode = taken }
        #expect(mode == "queue")
        #expect(texts(session) == ["two"])
        session.beginEdit(of: "one", target: .waiting(mode: "queue"))
        session.cancelPromptEdit()
        #expect(texts(session) == ["two", "one"])

        session.takeBack("two") { _, _ in }
        session.beginEdit(of: "two", target: .waiting(mode: "queue"))
        session.editor.replaceText(with: "two, better")
        session.submitCurrentDraft()
        #expect(session.promptEdit == nil)
        #expect(texts(session) == ["one", "two, better"])
    }

    @Test func quotesAndTextOutliveAnEdit() throws {
        let session = makeSession()
        defer { session.stop() }
        let quote = try #require(ComposerQuote(text: "some text", origin: .reply))
        session.quotes = [quote]
        session.editor.replaceText(with: "why?")
        session.beginEdit(of: "first prompt", target: .turn(id: "t1"))
        #expect(session.quotes.isEmpty, "they belong to the draft, not to the edited prompt")
        session.editor.replaceText(with: "a long rewrite")
        session.cancelPromptEdit()
        #expect(session.quotes == [quote])
        #expect(session.editor.textView.string == "why?")
        #expect(session.history.entries.suffix(2) == ["why?", "a long rewrite"])
    }

    @Test func aCommandSentInsteadLeavesTheWaitingMessageWaiting() {
        let session = makeSession()
        defer { session.stop() }
        session.beginEdit(of: "one", target: .waiting(mode: "queue"))
        session.editor.replaceText(with: "/compact")
        session.submitCurrentDraft()
        #expect(session.promptEdit == nil)
        #expect(texts(session) == ["one"])
    }

    @Test func aRefusalFromAnOlderHostIsRecognised() {
        #expect(ComposerSession.hostIsOlder("'edit_prompt' may not be called remotely."))
        #expect(!ComposerSession.hostIsOlder("That prompt is no longer in this conversation."))
        #expect(!ComposerSession.hostIsOlder(nil))
    }

    @Test func onlyAReplacementForThePromptRewinds() {
        let session = makeSession()
        defer { session.stop() }
        #expect(session.editMode(of: "better", replacing: "first") == "queue")
        #expect(session.editMode(of: "!ls", replacing: "first") == "shell")
        #expect(session.editMode(of: "/effort high", replacing: "first") == nil)
        #expect(session.editMode(of: "/skill:review b", replacing: "/skill:review a") == "command")
        #expect(session.editMode(of: "/tree", replacing: "/skill:review a") == nil)
    }

    @Test func aPromptIsFoundByItsTextOnceItsTurnIsSaved() {
        let store = ConversationTreeStore()
        store.apply(.history([
            .turnStarted(prompt: "same", isSide: false, runID: "t1"),
            .turnEnded(status: .complete),
            .turnEnded(status: .complete),
        ]))
        #expect(store.tree.runningTurn(saying: "same") == nil, "an earlier turn that said the same")
        store.apply(.turnStarted(prompt: "same", isSide: false, runID: ""))
        #expect(store.tree.runningTurn(saying: "same") == nil, "not saved yet")
        store.apply(.turnStarted(prompt: "same", isSide: false, runID: "t2"))
        #expect(store.tree.runningTurn(saying: " same\n") == "t2")
        #expect(store.tree.runningTurn(saying: "other") == nil)
    }

    @Test func promptsWithoutATurnYetCanBeEdited() throws {
        let scrollView = TranscriptScrollView(
            typography: .shared, theme: TranscriptTheme.make(background: .black, foreground: .white))
        let menus = scrollView.transcriptDocumentView.menus
        var waiting: String?
        menus.onEditTurn = { _, _ in }
        menus.onEditWaitingPrompt = { waiting = $0 }
        func item(_ id: String, main: Bool) -> TranscriptItem {
            TranscriptItem(
                id: id, payload: .prompt(label: "", text: id, isSide: false), spacingAfter: 0, isMainTurnPrompt: main)
        }
        let items = [item("\(LocalPrompt.idPrefix)1", main: false), item("live", main: true), item("steered", main: false)]
        for index in 0...1 {
            let actions = try #require(menus.turnRowActions(forItemAt: index, in: items))
            actions.onEdit?()
            #expect(waiting == items[index].id)
        }
        // It already joined a running turn, so there is no point to go back to.
        #expect(menus.turnRowActions(forItemAt: 2, in: items) == nil)
    }
}
