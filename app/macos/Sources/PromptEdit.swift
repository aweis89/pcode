import SwiftUI

/// A prompt already sent that is back in the composer to be changed. The conversation, and
/// a turn that is running, are left alone until the edit is sent.
struct PromptEdit: Equatable {
    enum Target: Equatable {
        /// The prompt that started this turn: sending goes back to before it.
        case turn(id: String)
        /// A message no model had yet, taken out of the queue; `mode` is how it was sent.
        case waiting(mode: String)
    }

    let target: Target
    let prompt: String
    /// What was in the composer, put back once the edit is sent or given up.
    let draft: String
    let quotes: [ComposerQuote]

    /// The turn whose prompt this is, which the transcript marks meanwhile.
    var turnID: String? {
        if case .turn(let id) = target { id } else { nil }
    }
}

extension ComposerSession {
    /// Put a sent prompt in the composer to change it, whatever the session is doing.
    func beginEdit(of prompt: String, target: PromptEdit.Target) {
        if promptEdit?.target == target, case .turn = target { return revealAndFocus() }
        if promptEdit != nil { cancelPromptEdit() }
        let draft = editor.textView.string
        // Also kept where ↑ finds it, should the pane close before the edit is over.
        if BlankPane.hasDraft(draft) { history.clear(current: draft) }
        promptEdit = PromptEdit(target: target, prompt: prompt, draft: draft, quotes: quotes)
        quotes = []
        editor.replaceText(with: prompt)
        revealAndFocus()
    }

    /// Bring the editor back from behind the docked sub-agents tray or an open question, and
    /// give it the keyboard: something was just put in it that the user has to see.
    func revealAndFocus() {
        if let overview = mountedOverview {
            MainActor.assumeIsolated {
                if overview.hidesComposerWhenDocked { overview.setComposerVisibleWhileDocked(true) }
            }
        }
        // A card just folded still answers for the keyboard until SwiftUI updates it.
        if questionCover.revealIfHidden() { focusEditor() } else { focus() }
    }

    /// The edit is over: the quotes that were above the editor come back. The caller sees to its text.
    @discardableResult
    func endPromptEdit() -> PromptEdit? {
        guard let edit = promptEdit else { return nil }
        promptEdit = nil
        quotes = edit.quotes + quotes
        return edit
    }

    /// Give up the edit: the draft comes back, and a waiting message waits again.
    func cancelPromptEdit() {
        quotes = []  // Any added since were for the edit.
        guard let edit = endPromptEdit() else { return }
        let text = editor.textView.string
        if text != edit.prompt, BlankPane.hasDraft(text) { history.clear(current: text) }
        editor.replaceText(with: edit.draft)
        sendAgain(edit)
        focus()
    }

    /// A message taken out of the queue for an edit that never replaced it waits again.
    private func sendAgain(_ edit: PromptEdit) {
        guard case .waiting(let mode) = edit.target else { return }
        // Sent as an interrupt, it did its interrupting the first time.
        send(.submit(text: edit.prompt, mode: mode == "interrupt" ? "queue" : mode))
    }

    /// How the host is to run `text` sent in place of `prompt`. Nil for a command that is no
    /// replacement for it, like a `/model` typed meanwhile, which must not rewind anything.
    func editMode(of text: String, replacing prompt: String) -> String? {
        if Self.isShellCommand(text) { return "shell" }
        guard text.hasPrefix("/"), !Self.isPathPrompt(text, catalog: completion.catalog) else { return "queue" }
        guard prompt.hasPrefix("/"), !Self.isBtwCommand(text),
              completion.catalog.handling(for: text) == .session else { return nil }
        return "command"
    }

    /// Send `text` in place of the prompt being edited. Returns whether it was taken.
    func submitEdit(_ raw: String, _ edit: PromptEdit, interrupt: Bool) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mode = editMode(of: text, replacing: edit.prompt) else {
            guard submit(text, interrupt: interrupt) else { return false }
            sendAgain(edit)
            return true
        }
        guard case .turn(let turnID) = edit.target else {
            if case .waiting(let mode) = edit.target, SendMode(rawValue: mode) != nil { selectSendMode(mode) }
            return submit(text, interrupt: interrupt)
        }
        guard connection == .attached else {
            showToast("Still connecting to the session. Try again in a moment.")
            if case .failed = connection { triggerManualReopen() }
            return false
        }
        noteUserSubmit(isPrompt: mode == "queue")
        transcript.editWasSent()
        if isConductor, let context = conductorContextProvider?() { sendIntent("set_conductor_context", [context]) }
        request("edit_prompt", [turnID, text, mode]) { [weak self] result, error in
            let reply = result as? [String: Any]
            guard let self, reply?["ok"] as? Bool != true else { return }
            if Self.hostIsOlder(error), !self.state.busy, self.state.queuedPrompts.isEmpty {
                return self.editOnOlderHost(edit, turnID: turnID, text: raw, mode: mode)
            }
            self.editFailed(edit, text: raw, reason: error ?? reply?["message"] as? String)
        }
        return true
    }

    /// A host started before the app was updated refuses calls it doesn't know (`Peer._answer`).
    static func hostIsOlder(_ error: String?) -> Bool {
        error?.hasSuffix("may not be called remotely.") == true
    }

    static let olderHostNotice = "This session started on an older pcode. Stop the turn first, or /restart, to edit."

    /// Idle, such a host can do it in two steps.
    private func editOnOlderHost(_ edit: PromptEdit, turnID: String, text: String, mode: String) {
        request("navigate_tree", [turnID, true]) { [weak self] result, error in
            guard let self else { return }
            let reply = result as? [String: Any]
            guard reply?["ok"] as? Bool == true else {
                return self.editFailed(edit, text: text, reason: error ?? reply?["message"] as? String)
            }
            let sent = text.trimmingCharacters(in: .whitespacesAndNewlines)
            self.send(mode == "command" ? .command(sent) : .submit(text: sent, mode: mode))
        }
    }

    /// The host refused the edit, or never got it: back in the composer, unless
    /// something else has been typed there since.
    private func editFailed(_ edit: PromptEdit, text: String, reason: String?) {
        let untouched = promptEdit == nil && editor.textView.string == edit.draft && quotes == edit.quotes
        if untouched {
            promptEdit = edit
            quotes = []
            editor.replaceText(with: text)
        } else {
            transcript.releaseSentEdit()
        }
        let reason = Self.hostIsOlder(reason) ? Self.olderHostNotice : reason ?? "The prompt couldn't be edited."
        showToast(untouched ? reason : "\(reason) ↑ brings your edit back.", seconds: 6)
    }
}

extension SessionPane {
    /// Edit the prompt of `turnID`; `shown` is its text in the transcript.
    @MainActor func editPrompt(turnID: String, shown: String) {
        let saved = treeStore.tree.nodesByID[turnID]?.prompt ?? ""
        composer.beginEdit(of: saved.isEmpty ? shown : saved, target: .turn(id: turnID))
    }

    /// Edit a message whose turn is not known yet. One in the transcript may have started
    /// a turn by now (`startsTurn`); one in the queue may have joined the running turn, and
    /// then there is no point to go back to.
    @MainActor func editWaitingPrompt(_ text: String, startsTurn: Bool) {
        composer.takeBack(text) { [weak self] mode, error in
            guard let self else { return }
            if let mode {
                self.composer.beginEdit(of: text, target: .waiting(mode: mode))
            } else if startsTurn, let turnID = self.treeStore.tree.runningTurn(saying: text) {
                self.editPrompt(turnID: turnID, shown: text)
            } else if let error {
                self.composer.showToast(ComposerSession.hostIsOlder(error) ? ComposerSession.olderHostNotice : error)
            } else {
                self.composer.showToast(
                    startsTurn ? "That prompt is just starting. Try again in a moment."
                        : "The model already has that message. Edit the prompt that started the turn instead.")
            }
        }
    }
}

extension ConversationTree {
    /// The turn running now, if `text` started it and the journal has it. Never an earlier
    /// one that said the same.
    func runningTurn(saying text: String) -> String? {
        guard let id = activeID, let node = nodesByID[id], node.status == .running,
              node.kind == .turn, !node.continuation, !node.isSyntheticLive,
              node.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
              == text.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        return id
    }
}

/// Above the editor while a sent prompt is being changed: what sending will do, and a way out.
struct PromptEditBar: View {
    @ObservedObject var session: ComposerSession
    let edit: PromptEdit
    let accent: Color
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    static func detail(for target: PromptEdit.Target, turnRunning: Bool) -> String {
        switch target {
        case .waiting: return "It waits until you send it again"
        case .turn:
            return turnRunning
                ? "Sending stops the current turn and continues from here"
                : "Sending continues from here on a new branch"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent)
            Text("Editing prompt")
                .font(.system(size: 12, weight: .semibold))
                .fixedSize()
            Text(Self.detail(for: edit.target, turnRunning: session.isTurnRunning))
                .font(.system(size: 11))
                .foregroundStyle(surfaceColors.foreground.opacity(0.55))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button { session.cancelPromptEdit() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(surfaceColors.foreground.opacity(0.55))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel edit (Esc)")
            .accessibilityLabel("Cancel edit")
        }
        .foregroundStyle(surfaceColors.foreground.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        // The accent the prompt itself is outlined with, so the two read as one thing.
        .background(RoundedRectangle(cornerRadius: 8).fill(accent.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.55), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}
