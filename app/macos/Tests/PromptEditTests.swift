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

    @Test func editingBringsBackATuckedAwayComposer() {
        let session = makeSession()
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: "/tmp", sessionID: nil)
        let overview = pane.agentsStore.overview
        session.editor.replaceText(with: "half typed")
        overview.canDock = true
        overview.open()
        overview.setComposerVisibleWhileDocked(true)
        overview.toggleComposerWhileDocked()
        pane.setAgentOverviewMounted(true)
        #expect(overview.hidesComposerWhenDocked)
        // There was a draft already, so nothing else brings the composer back.
        session.beginEdit(of: "first prompt", target: .turn(id: "t1"))
        #expect(!overview.hidesComposerWhenDocked)
    }

    @Test func editingTakesTheKeyboardFromAnOpenQuestion() throws {
        let session = makeSession()
        defer { session.stop() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        let id = UUID()
        var folded = false
        var cardFocused = false
        session.questionCover.setRevealer(id: id) { folded = true; return true }
        session.questionCover.setFocus(id: id, view: NSView()) { cardFocused = true; return true }
        session.beginEdit(of: "first prompt", target: .turn(id: "t1"))
        #expect(folded)
        #expect(!cardFocused, "a digit typed next would answer the question")
        // The editor is mounted once the card has folded.
        content.addSubview(session.editor)
        #expect(window.firstResponder === session.editor.textView)
    }

    @Test func aWindowCanBeFreedWhileItsEditorHasTheKeyboard() throws {
        let session = makeSession()
        defer { session.stop() }
        weak var freed: NSWindow?
        try autoreleasepool {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            try #require(window.contentView).addSubview(session.editor)
            #expect(window.makeFirstResponder(session.editor.textView))
            freed = window
        }
        #expect(freed == nil)
    }

    @Test func theEditedPromptIsMarkedUntilTheEditIsOver() throws {
        let session = makeSession()
        defer { session.stop() }
        let scrollView = TranscriptScrollView(
            typography: .shared, theme: TranscriptTheme.make(background: .black, foreground: .white))
        scrollView.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        let doc = scrollView.transcriptDocumentView
        doc.menus.onEditTurn = { _, _ in }
        session.transcript.attach(sessionID: nil, documentView: doc)
        doc.reloadHistory {
            for (turn, prompt) in [("t1", "First prompt"), ("t2", "Second prompt")] {
                doc.beginStreamingTurn(prompt: prompt, isSide: false, turnID: turn, forcePin: false, reveal: false)
                doc.finishStreamingTurn(status: .complete, reveal: false)
            }
        }
        scrollView.layoutSubtreeIfNeeded()
        func marks() -> [Bool] {
            doc.subviews.compactMap { $0 as? PromptRowView }
                .filter { !$0.isHidden }
                .sorted { $0.frame.minY < $1.frame.minY }
                .map(\.isBeingEdited)
        }
        #expect(marks() == [false, false])
        session.beginEdit(of: "First prompt", target: .turn(id: "t1"))
        #expect(marks() == [true], "the turn below is folded away")
        session.beginEdit(of: "Second prompt", target: .turn(id: "t2"))
        #expect(marks() == [false, true])
        session.cancelPromptEdit()
        #expect(marks() == [false, false])
    }

    /// Three finished turns, tall enough to scroll, in a window.
    private func makeTranscript() -> (TranscriptScrollView, NSWindow) {
        let scrollView = TranscriptScrollView(
            typography: .shared, theme: TranscriptTheme.make(background: .black, foreground: .white))
        scrollView.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        let window = NSWindow(
            contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(scrollView)
        let doc = scrollView.transcriptDocumentView
        doc.menus.onEditTurn = { _, _ in }
        doc.reloadHistory { addTurns(1...3, to: doc) }
        scrollView.layoutSubtreeIfNeeded()
        return (scrollView, window)
    }

    private func addTurns(_ turns: ClosedRange<Int>, to doc: TranscriptDocumentView) {
        for turn in turns {
            doc.beginStreamingTurn(
                prompt: "Prompt \(turn)", isSide: false, turnID: "t\(turn)", forcePin: false, reveal: false)
            doc.beginStreamingMessage(id: "m\(turn)")
            doc.appendStreamingDelta(
                (1...20).map { "Paragraph \($0) of answer \(turn)." }.joined(separator: "\n\n"), reveal: false)
            doc.finishStreamingTurn(status: .complete, reveal: false)
        }
    }

    private func top(of turn: String, in scrollView: TranscriptScrollView) throws -> CGFloat {
        let doc = scrollView.transcriptDocumentView
        let index = try #require(doc.items.firstIndex { $0.isMainTurnPrompt && $0.turnID == turn })
        return doc.layoutEngine.entries[index].yOffset - scrollView.contentView.bounds.minY
    }

    private func mark(in doc: TranscriptDocumentView) -> EditFoldMark? {
        doc.items.lazy.compactMap { if case .editFold(let mark) = $0.payload { mark } else { nil } }.first
    }

    @Test func editingFoldsWhatIsBelowThePromptAndCancellingPutsItBack() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        let before = doc.items.map(\.id)
        doc.scrollToTurn("t2", offset: -120)
        let place = try top(of: "t2", in: scrollView)

        doc.setEditingTurn("t2")
        #expect(mark(in: doc) == EditFoldMark(laterTurns: 1, isExpanded: false))
        #expect(doc.items.last?.id == EditFold.rowID)
        #expect(doc.items.dropLast().map(\.id) == Array(before.prefix(doc.items.count - 1)))
        // The prompt is down by the composer now.
        #expect(try top(of: "t2", in: scrollView) > 350)

        doc.setEditingTurn(nil)
        #expect(doc.items.map(\.id) == before)
        #expect(abs(try top(of: "t2", in: scrollView) - place) < 1)
    }

    @Test func findReadsWhatTheChipHides() {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t2")
        scrollView.isFindBarVisible = true
        #expect(mark(in: doc)?.isExpanded == true)
    }

    @Test func anEditStartedWhileFindIsUpKeepsItsRowsReadable() {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        scrollView.isFindBarVisible = true
        doc.setEditingTurn("t2")
        #expect(mark(in: doc)?.isExpanded == true)
        doc.toggleEditFold()
        #expect(!scrollView.isFindBarVisible && doc.hidesRowsBelowEdit)
    }

    @Test func sendingTheFirstPromptLeavesNoGapAboveTheNewOne() {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t1")
        #expect(doc.layoutEngine.topPadding > 200)
        doc.editWasSent()
        doc.setEditingTurn(nil)
        // The composer hears of the turn first: the old answer must not come back for it.
        doc.setTurnLive(true) { _ in NSView() }
        #expect(doc.hidesRowsBelowEdit)
        doc.replaceHostHistory(showThinking: nil) { _ in }
        #expect(doc.editFold == nil)
        addTurns(4...4, to: doc)
        #expect(doc.layoutEngine.entries.first?.yOffset == TranscriptDocumentView.baseTopPadding)
    }

    @Test func aSentEditThatNeverSwitchedBranchesShowsItsRowsForTheNextTurn() {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t2")
        doc.editWasSent()
        doc.setEditingTurn(nil)
        addTurns(4...4, to: doc)
        #expect(doc.editFold == nil && !doc.hidesRowsBelowEdit)
        #expect(doc.items.contains { $0.turnID == "t4" })
    }

    @Test func aTurnStartingByItselfDoesNotMoveTheFirstPrompt() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t1")
        let place = try top(of: "t1", in: scrollView)
        doc.setTurnLive(true) { _ in NSView() }
        #expect(!doc.hidesRowsBelowEdit)
        #expect(abs(try top(of: "t1", in: scrollView) - place) < 1)
        // Out of sight, the room above it goes without moving what is on screen.
        doc.scrollToTurn("t3")
        let later = try top(of: "t3", in: scrollView)
        doc.setTurnLive(false) { _ in NSView() }
        doc.dropSpareTopRoom()
        #expect(doc.layoutEngine.topPadding == TranscriptDocumentView.baseTopPadding)
        #expect(abs(try top(of: "t3", in: scrollView) - later) < 1)
    }

    @Test func spareRoomGoesFromAPinnedViewWithoutMovingTheAnswer() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t1")
        doc.setTurnLive(true) { _ in NSView() }
        #expect(doc.layoutEngine.topPadding > 200)
        doc.scrollToBottomAndPin()
        doc.setTurnLive(false) { _ in NSView() }
        let place = try top(of: "t3", in: scrollView)
        doc.dropSpareTopRoom()
        #expect(doc.layoutEngine.topPadding == TranscriptDocumentView.baseTopPadding)
        #expect(abs(try top(of: "t3", in: scrollView) - place) < 1)
    }

    @Test func aShorterWindowKeepsThePromptByTheComposer() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t1")
        let gap = scrollView.frame.height - (try top(of: "t1", in: scrollView))
        scrollView.setFrameSize(NSSize(width: 700, height: 350))
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(scrollView.frame.height - (try top(of: "t1", in: scrollView)) - gap) < 1)
    }

    @Test func cancellingWithTheRowsOpenLeavesTheReaderWhereTheyAre() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t2")
        doc.toggleEditFold()
        doc.scrollToTurn("t3", offset: -60)
        let place = try top(of: "t3", in: scrollView)
        doc.setEditingTurn(nil)
        #expect(mark(in: doc) == nil)
        #expect(abs(try top(of: "t3", in: scrollView) - place) < 1)
    }

    @Test func aTallerWindowKeepsThePromptByTheComposer() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t1")
        let gap = scrollView.frame.height - (try top(of: "t1", in: scrollView))
        scrollView.setFrameSize(NSSize(width: 700, height: 700))
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(scrollView.frame.height - (try top(of: "t1", in: scrollView)) - gap) < 1)
    }

    @Test func theFirstPromptReachesTheComposerToo() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        let height = doc.layoutEngine.totalHeight
        doc.setEditingTurn("t1")
        #expect(mark(in: doc)?.laterTurns == 2)
        #expect(try top(of: "t1", in: scrollView) > 350)
        doc.setEditingTurn(nil)
        #expect(doc.layoutEngine.entries.first?.yOffset == TranscriptDocumentView.baseTopPadding)
        #expect(doc.layoutEngine.totalHeight > height * 0.8)
    }

    @Test func theChipShowsTheRowsWhileTheEditGoesOnAndPutsThemAwayAgain() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        let before = doc.items.map(\.id)
        doc.setEditingTurn("t2")
        doc.toggleEditFold()
        #expect(mark(in: doc)?.isExpanded == true)
        #expect(doc.items.map(\.id).filter { $0 != EditFold.rowID } == before)
        doc.toggleEditFold()
        #expect(doc.items.last?.id == EditFold.rowID)
        // A jump above the prompt leaves them; one to a row that is put away brings it back.
        #expect(doc.scrollToTurn("t1"))
        #expect(mark(in: doc)?.isExpanded == false)
        #expect(doc.scrollToTurn("t3"))
        #expect(mark(in: doc)?.isExpanded == true)
        doc.setEditingTurn(nil)
        #expect(doc.items.map(\.id) == before)
    }

    @Test func aSentEditKeepsTheRowsAwayUntilTheNewBranchIsHere() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t2")
        doc.editWasSent()
        doc.setEditingTurn(nil)
        #expect(doc.hidesRowsBelowEdit, "the old answer must not flash back")
        doc.reloadHistory { addTurns(1...1, to: doc) }
        #expect(doc.editFold == nil && mark(in: doc) == nil)

        // Refused, with something else typed meanwhile: the edit is not coming back.
        doc.reloadHistory { addTurns(1...3, to: doc) }
        let before = doc.items.map(\.id)
        doc.setEditingTurn("t2")
        doc.editWasSent()
        doc.setEditingTurn(nil)
        doc.releaseSentEdit()
        #expect(doc.items.map(\.id) == before)
    }

    @Test func rowsThatArriveDuringAnEditStayUnderTheChip() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t2")
        let folded = doc.items.map(\.id)
        doc.upsertItem(TranscriptItem(
            id: "late", payload: .note(text: "Job finished", tone: .info), spacingAfter: 8, revision: 0))
        #expect(doc.items.map(\.id) == folded)
        doc.setEditingTurn(nil)
        #expect(doc.items.last?.id == "late")
    }

    @Test func aRunningTurnIsNeverFoldedAway() throws {
        let (scrollView, window) = makeTranscript()
        defer { window.close() }
        let doc = scrollView.transcriptDocumentView
        doc.setEditingTurn("t2")
        let place = try top(of: "t2", in: scrollView)
        doc.setTurnLive(true) { _ in NSView() }
        #expect(!doc.hidesRowsBelowEdit)
        #expect(abs(try top(of: "t2", in: scrollView) - place) < 1, "the prompt must not move by itself")
        doc.setEditingTurn(nil)
        doc.setEditingTurn("t2")
        #expect(!doc.hidesRowsBelowEdit)
        #expect(doc.menus.editingTurnID == "t2")
    }

    @Test func everyPromptStyleOutlinesTheEditedPromptWithoutCoveringOrMovingIt() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        for style in PromptStyle.allCases {
            let row = PromptRowView(frame: .zero)
            // Long enough to run under the buttons where a style puts them over the text.
            let text = String(repeating: "a long prompt ", count: 40)
            func configure(edited: Bool) -> CGFloat {
                row.configure(
                    attributedText: NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)]),
                    isSidePrompt: false, style: style, width: 600, theme: theme, selectedRange: nil, promptText: text,
                    turnActions: TurnRowActions(
                        turnID: "t1", promptText: text, isActiveHead: true, isBusy: false, onEdit: {},
                        onBranchFromHere: nil, onBuildMoreMenu: nil, isBeingEdited: edited))
            }
            let height = configure(edited: false)
            #expect(configure(edited: true) == height, "\(style)")
            #expect(row.hasEditOutline, "\(style)")
            #expect(!(row.hasOpaqueActionBackdrop && row.isActionBarVisible), "\(style)")
            _ = configure(edited: false)
            #expect(!row.hasEditOutline, "\(style)")
        }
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
