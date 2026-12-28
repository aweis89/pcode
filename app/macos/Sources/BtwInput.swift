import AppKit
import Combine

/// The `/btw` side chat's composer: the main composer's editor (`ComposerEditorView`,
/// with its vi mode, dictation, image paste and typography) wired to the side thread.
///
/// The session keeps it, as it keeps the main editor, so an unsent draft survives closing
/// the side chat and switching panes.
final class BtwInput: ObservableObject {
    @Published private(set) var hasDraft = false
    /// What the next question here is about (`askBtw`), above the editor.
    @Published var quotes: [ComposerQuote] = []
    /// The model and effort the pills chose for what this side chat sends next; nil
    /// keeps the thread's own (or the conversation's, for a new thread).
    @Published var targetModel: String?
    @Published var targetEffort: String?
    /// How the next follow-up goes to an answer still running: steering unless picked otherwise,
    /// for one message. Separate from the conversation's own send mode.
    @Published private var pickedMode = SendMode.steering
    /// A model or effort pick can't join a running answer, so it waits, as the host has it
    /// (`SideQuestions.follow_up`).
    private var picksTarget: Bool {
        ComposerSession.btwTargetWord(model: targetModel, effort: targetEffort) != nil
    }
    var sendModes: [SendMode] { picksTarget ? [.queue] : SendMode.sideModes }
    var sendMode: SendMode {
        get { picksTarget ? .queue : pickedMode }
        set { if !picksTarget { pickedMode = newValue } }
    }
    /// Bumped by the Insert File shortcut: the card anchors the picker, so it opens it.
    @Published private(set) var filePickerToken = 0
    /// Set while dictation edits the text (`DictationTarget`).
    var settingText = false

    private weak var session: ComposerSession?
    /// Up/Down recall of what was asked here; side questions leave no draft files.
    private let history = PromptHistory()
    /// A first question sent from a new thread and still in the input, waiting for its
    /// thread to open.
    private struct SentQuestion {
        let text: String
        let target: String?
        let quotes: [ComposerQuote]
        /// The threads there were already: opening one of these is not its answer.
        let threads: Set<String>
        let at: Date
    }
    private var sentFirstQuestion: SentQuestion?
    /// How long sending the same first question again is taken for a double press, which
    /// would start a second thread. A refusal shows only in the conversation, so after
    /// this it can be sent again unchanged.
    var resendDelay: TimeInterval = 3
    /// Focus was asked for before the text view was in a window.
    private var wantsFocus = false
    private var editorMade = false

    init(session: ComposerSession) {
        self.session = session
    }

    lazy var editor: ComposerEditorView = {
        let editor = ComposerEditorView()
        editorMade = true
        editor.textView.setAccessibilityLabel("Side message")
        wire(editor.textView)
        return editor
    }()
    /// The text view, once the side chat has mounted it (nil before, without making one).
    var textView: ComposerTextView? { editorMade ? editor.textView : nil }

    private func wire(_ textView: ComposerTextView) {
        textView.onAction = { [weak self] action in self?.perform(action) ?? false }
        textView.onClose = { [weak self] in self?.dismiss() }
        textView.isMenuOpen = { [weak self] in self?.session?.btwCompletion.isOpen ?? false }
        textView.onTextChange = { [weak self] text, caret in self?.textChanged(text, caret: caret.location) }
        textView.onCaretMove = { [weak self, weak textView] in
            guard let self, let textView, !self.settingText,
                  let completion = self.session?.btwCompletion, completion.isOpen else { return }
            completion.update(text: textView.string, caret: textView.selectedRange().location)
        }
        textView.onViModeChange = { [weak self] mode in
            if mode != .insert, let completion = self?.session?.btwCompletion, completion.isOpen { completion.dismiss() }
        }
        // The leader's shortcuts belong to the session, whichever composer has the keyboard.
        textView.onViLeaderPending = { [weak self] in self?.session?.showLeaderHint() }
        textView.onViLeader = { [weak self] key in self?.session?.runLeaderShortcut(key) }
        textView.onPasteImage = { [weak self] board in
            guard PastedImage.canPaste(board) else { return false }
            PastedImage.paste(from: board) { pasted in
                DispatchQueue.main.async {
                    guard let self, let textView = self.textView,
                          self.session?.insertPasted(pasted, into: textView) == true else { return }
                    // Closed meanwhile: the image waits in the draft, without asking for focus.
                    if textView.window != nil { self.focus() }
                }
            }
            return true
        }
        textView.dictationTarget = self
        textView.onDictationKey = { [weak self] event, keyEquivalent in
            guard let self, Thread.isMainThread else { return false }
            return MainActor.assumeIsolated {
                Dictation.shared.handleKey(event, in: self, keyEquivalent: keyEquivalent)
            }
        }
        textView.onWindowChange = { [weak self] in self?.windowChanged() }
    }

    // MARK: Text

    private func textChanged(_ text: String, caret: Int) {
        let nonEmpty = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasDraft != nonEmpty { hasDraft = nonEmpty }
        refreshCommandMark()
        if text.isEmpty, Thread.isMainThread {
            MainActor.assumeIsolated { DictationLog.shared.draftEmptied(self) }
        }
        guard !settingText else { return }
        // Dictation ends on an edit it didn't make.
        if Thread.isMainThread {
            MainActor.assumeIsolated { Dictation.shared.draftEdited(in: self) }
        }
        guard let session else { return }
        if session.btwError != nil { session.btwError = nil }
        // Vi normal-mode edits (`x`, `p`, `u`) never open the menu.
        if textView?.viInserting ?? true { session.btwCompletion.update(text: text, caret: caret) }
    }

    /// Mark a leading `/command` as the side chat's own commands know it.
    func refreshCommandMark() {
        guard let textView, let session else { return }
        editor.updateCommandColor(
            for: ComposerDraftMode.classify(textView.string, catalog: session.btwCompletion.catalog))
    }

    /// The draft is one of the side chat's commands, which run at once whatever the send mode.
    var isCommand: Bool {
        guard let textView, let session else { return false }
        return ComposerDraftMode.classify(textView.string, catalog: session.btwCompletion.catalog).isCommand
    }

    /// Replace the draft, without opening the completion menu.
    private func replaceText(with text: String) {
        settingText = true
        editor.replaceText(with: text)
        settingText = false
        session?.btwCompletion.close()
    }

    private func clearText(undoable: Bool = false) {
        editor.clearText(undoable: undoable)
        session?.btwCompletion.close()
    }

    /// The side chat is about to show `thread` (`newBtwThread` for none yet).
    func threadChanged(to thread: String) {
        // The pills show the newly shown thread's own model and effort again.
        targetModel = nil
        targetEffort = nil
        pickedMode = .steering
        // A first question stays in the input until its thread opens (`submitBtw`).
        guard thread != ComposerSession.newBtwThread, let sent = sentFirstQuestion,
              !sent.threads.contains(thread) else { return }
        sentFirstQuestion = nil
        // Sent, even if the text has been edited since.
        quotes.removeAll { sent.quotes.contains($0) }
        guard let text = textView?.string,
              text.trimmingCharacters(in: .whitespacesAndNewlines) == sent.text else { return }
        history.send(text)
        noteDictationSent(sent.text)
        clearText()
    }

    /// The dictation log keeps what became of dictated words.
    private func noteDictationSent(_ text: String) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { DictationLog.shared.sent(text, from: self) }
    }

    // MARK: Sending

    func submit() {
        guard let session, let raw = textView?.string else { return }
        session.btwCompletion.close()
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, session.btwDrawer.isOpen, let thread = session.btwDrawer.thread?.thread else { return }
        let target = ComposerSession.btwTargetWord(model: targetModel, effort: targetEffort)
        // Only a question takes them along; the side chat's other commands leave them.
        let asked = ComposerSession.isBtwQuestion(text) ? quotes : []
        if thread == ComposerSession.newBtwThread {
            if let sent = sentFirstQuestion, sent.text == text, sent.target == target, sent.quotes == asked,
               Date().timeIntervalSince(sent.at) < resendDelay { return }
            sentFirstQuestion = SentQuestion(
                text: text, target: target, quotes: asked,
                threads: Set(ComposerSession.threads(session.asideList)), at: Date())
        }
        let (model, effort) = (targetModel, targetEffort)
        // One sent while an answer runs waits its turn, and leaves the reader where they are.
        let startsTurn = ComposerSession.isBtwQuestion(text)
            && session.btwDrawer.thread?.asides.last?.isRunning != true
        let accepted = session.submitBtw(text, about: asked, target: target, mode: sendMode) { [weak self] restored in
            guard let self, !self.hasDraft else { return }
            self.replaceText(with: restored)
            if self.quotes.isEmpty { self.quotes = asked }
            self.targetModel = model
            self.targetEffort = effort
        }
        if accepted {
            sentFirstQuestion = nil
            if startsTurn, let transcript = session.btwDrawer.contentView as? BtwTranscriptHostView {
                // The view may rest at the last answer's first line: follow the new question.
                transcript.scrollView.transcriptDocumentView.scrollToBottomAndPin(byReader: true)
            }
            // Picks go with one message; the thread carries them on by itself.
            targetModel = nil
            targetEffort = nil
            pickedMode = .steering
            history.send(raw)
            noteDictationSent(text)
            clearText()
            quotes.removeAll { asked.contains($0) }
        } else if session.btwError != nil {
            sentFirstQuestion = nil
        }
    }

    // MARK: Focus

    func focus() {
        if let window = editor.textView.window {
            wantsFocus = false
            window.makeFirstResponder(editor.textView)
        } else {
            wantsFocus = true
        }
    }

    /// The side chat closed: a request it never honored must not take the keyboard later.
    func cancelPendingFocus() {
        wantsFocus = false
    }

    private func windowChanged() {
        if editor.textView.window != nil {
            guard wantsFocus else { return }
            // After SwiftUI has finished mounting the card.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsFocus else { return }
                self.focus()
            }
            return
        }
        // As the main composer: closing lands the dictation, but SwiftUI can remount the
        // editor in passing, so only a lasting absence counts.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.editor.textView.window == nil else { return }
            MainActor.assumeIsolated { Dictation.shared.composerLeftWindow(self) }
        }
    }

    /// Close the side chat and go back to the main composer.
    func dismiss() {
        session?.closeBtw()
        session?.focus()
    }

    // MARK: Keys

    private func perform(_ action: ComposerTextView.Action) -> Bool {
        guard let session else { return false }
        let textView = editor.textView
        let completion = session.btwCompletion
        switch action {
        case .submit, .interruptSubmit:
            // First Enter takes a selected completion; the next one sends.
            if let row = completion.chosen {
                completion.take(row, into: textView)
            } else {
                submit()
            }
        case .newline, .submitToEveryone:
            return false
        case .clearOrCancel:
            // As the main composer: never discard a draft and stop an answer in one keypress.
            if !textView.string.isEmpty {
                history.clear(current: textView.string)
                clearText(undoable: true)
            } else if session.asideList.contains(where: { $0["status"] as? String == "running" }) {
                session.cancelBtw()
            }
        case .cycleSendMode:
            sendMode = sendMode.next(in: sendModes)
        case .historyPrevious, .historyNext:
            let current = textView.string
            guard let text = action == .historyPrevious ? history.up(current: current) : history.down(current: current)
            else { return false }
            replaceText(with: text)
        case .menuPrevious, .menuNext:
            completion.move(action == .menuPrevious ? -1 : 1)
        case .menuAccept:
            if let row = completion.offered { completion.take(row, into: textView) }
        case .menuClose:
            completion.dismiss()
        case .complete:
            completion.complete(in: textView)
        case .openFilePicker:
            filePickerToken &+= 1
        case .showPlan:
            session.togglePlan()
        case .escape, .toggleBtw:
            dismiss()
        case .nextThread:
            _ = session.nextBtwThread()
        }
        return true
    }
}

extension BtwInput: DictationTarget {
    var dictationTextView: NSTextView? { textView }
    func dictationToast(_ text: String, seconds: TimeInterval) { session?.showToast(text, seconds: seconds) }
    func submitCurrentDraft() { submit() }
    var spokenCommands: CommandCatalog? { session?.btwCompletion.catalog }
}
