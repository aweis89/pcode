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
}

extension ComposerSession {
    /// Put a sent prompt in the composer to change it, whatever the session is doing.
    func beginEdit(of prompt: String, target: PromptEdit.Target) {
        if promptEdit != nil { cancelPromptEdit() }
        promptEdit = PromptEdit(target: target, prompt: prompt, draft: editor.textView.string)
        editor.replaceText(with: prompt)
        focus()
    }

    /// Give up the edit: the draft comes back, and a waiting message waits again.
    func cancelPromptEdit() {
        guard let edit = promptEdit else { return }
        promptEdit = nil
        editor.replaceText(with: edit.draft)
        if case .waiting(let mode) = edit.target {
            // Sent as an interrupt, it did its interrupting the first time.
            send(.submit(text: edit.prompt, mode: mode == "interrupt" ? "queue" : mode))
        }
        focus()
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
        guard case .turn(let turnID) = edit.target, let mode = editMode(of: text, replacing: edit.prompt) else {
            if case .waiting(let mode) = edit.target, SendMode(rawValue: mode) != nil { selectSendMode(mode) }
            return submit(text, interrupt: interrupt)
        }
        guard connection == .attached else {
            showToast("Still connecting to the session. Try again in a moment.")
            if case .failed = connection { triggerManualReopen() }
            return false
        }
        noteUserSubmit(isPrompt: mode == "queue")
        if isConductor, let context = conductorContextProvider?() { sendIntent("set_conductor_context", [context]) }
        request("edit_prompt", [turnID, text, mode]) { [weak self] result, error in
            let reply = result as? [String: Any]
            guard let self, reply?["ok"] as? Bool != true else { return }
            self.editFailed(edit, text: raw, reason: error ?? reply?["message"] as? String)
        }
        return true
    }

    /// The host refused the edit, or never got it: back in the composer, unless
    /// something else has been typed there since.
    private func editFailed(_ edit: PromptEdit, text: String, reason: String?) {
        let untouched = promptEdit == nil && editor.textView.string == edit.draft
        if untouched {
            promptEdit = edit
            editor.replaceText(with: text)
        }
        let reason = reason ?? "The prompt couldn't be edited."
        showToast(untouched ? reason : "\(reason) ↑ brings your edit back.", seconds: 6)
    }
}

extension SessionPane {
    /// Edit the prompt of `turnID`; `shown` is its text in the transcript.
    @MainActor func editPrompt(turnID: String, shown: String) {
        let saved = treeStore.tree.nodesByID[turnID]?.prompt ?? ""
        composer.beginEdit(of: saved.isEmpty ? shown : saved, target: .turn(id: turnID))
    }

    /// Edit a message whose turn is not known yet: it waits to be sent, or has only just
    /// started one.
    @MainActor func editWaitingPrompt(_ text: String) {
        composer.takeBack(text) { [weak self] mode in
            guard let self else { return }
            if let mode {
                self.composer.beginEdit(of: text, target: .waiting(mode: mode))
            } else if let turnID = self.treeStore.tree.newestTurn(saying: text) {
                self.editPrompt(turnID: turnID, shown: text)
            } else {
                self.composer.showToast("The model is just getting that message. Try again in a moment.")
            }
        }
    }
}

extension ConversationTree {
    /// The latest turn on the active branch that `text` started, if the journal has it.
    func newestTurn(saying text: String) -> String? {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return activePath().last { id in
            guard let node = nodesByID[id] else { return false }
            return node.kind == .turn && !node.continuation && !node.isSyntheticLive
                && node.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == wanted
        }
    }
}

/// Above the editor while a sent prompt is being changed: what sending will do, and a way out.
struct PromptEditBar: View {
    @ObservedObject var session: ComposerSession
    let edit: PromptEdit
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
                .font(.system(size: 11, weight: .medium))
            Text("Editing prompt")
                .font(.system(size: 12, weight: .medium))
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
        .background(RoundedRectangle(cornerRadius: 8).fill(surfaceColors.foreground.opacity(0.06)))
        .accessibilityElement(children: .contain)
    }
}
