import SwiftUI

/// What a fork starts from: a session and optionally one of its finished answers' turns.
struct ForkTarget: Identifiable, Equatable {
    let id = UUID()
    let session: String
    let title: String
    /// Non-nil when forking from a specific answer; nil forks from the session's active tip.
    let turn: String?
    /// One-line summary of the answer being forked from, when `turn` is set.
    let excerpt: String?
    let choice: ModelChoice
    let isWorking: Bool
    let hasUncommittedChanges: Bool

    /// Only what the user actually changed relative to `choice`, so leaving the model alone
    /// keeps the source session's team or Auto choice intact.
    static func modelDelta(from initial: ModelChoice, to selected: ModelChoice) -> ModelChoice {
        if selected.model != initial.model {
            return ModelChoice(model: selected.model, effort: selected.effort)
        }
        let initialEffort = initial.effort == "default" ? "" : initial.effort
        let selectedEffort = selected.effort == "default" ? "" : selected.effort
        if selectedEffort != initialEffort {
            return ModelChoice(model: "", effort: selected.effort.isEmpty ? "default" : selected.effort)
        }
        return ModelChoice()
    }

    /// First readable line of an answer's markdown, for the sheet's source preview.
    static func excerpt(from markdown: String, limit: Int = 140) -> String? {
        let line = markdown
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
            .map {
                $0.replacingOccurrences(of: #"^#{1,6}(?:\s+|$)"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            .first { !$0.isEmpty }
        guard let line else { return nil }
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }
}

/// Forks a session (optionally from a specific turn), letting the user change its model or
/// write its first message right away while staying unblocked.
struct ForkSessionView: View {
    let target: ForkTarget
    let onFork: (String) -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var voice = VoiceDraft()
    @AppStorage("PCodeSpeechCleanup") private var cleanup = true
    @State private var text = ""
    @State private var files: [Attachment] = []
    @State private var isAttaching = false
    @State private var choice: ModelChoice
    @State private var isPicking = false
    @State private var isForking = false
    @State private var problem: String?

    init(target: ForkTarget, onFork: @escaping (String) -> Void) {
        self.target = target
        self.onFork = onFork
        _choice = State(initialValue: target.choice)
    }

    private var hasMessage: Bool {
        !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canFork: Bool {
        guard gateway.status == .connected, !isForking, !isAttaching else { return false }
        return !voice.active || voice.listening
    }

    private var confirmTitle: String {
        if voice.active { return "Finish and Fork" }
        return hasMessage ? "Fork & Send" : "Fork"
    }

    var body: some View {
        let input = AttachmentInput(
            files: $files, problem: $problem, isLoading: $isAttaching, limit: gateway.uploadLimit)
        NavigationStack {
            Form {
                if case .failed = gateway.status {
                    Button("Reconnect to Mac") { gateway.retry() }
                }
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(target.title, systemImage: "arrow.triangle.branch")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                        if let excerpt = target.excerpt {
                            Text("After “\(excerpt)”")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else {
                            Text(target.isWorking ? "From current session (still running)" : "From latest turn")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if target.hasUncommittedChanges {
                        Label {
                            Text("Uncommitted changes stay behind — fork starts from HEAD in a new worktree.")
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                        .font(.footnote)
                    }
                    if target.turn == nil && target.isWorking {
                        Label(
                            "Leave the message blank to edit the running turn’s prompt, or write a follow-up.",
                            systemImage: "info.circle"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                } footer: {
                    if !target.hasUncommittedChanges {
                        Text("Starts in a new git worktree branched from HEAD.")
                    }
                }
                if !gateway.models.isEmpty {
                    ModelPill(title: "Model", choice: choice, isPicking: $isPicking)
                        .disabled(voice.active)
                }
                Section {
                    MessageField(placeholder: "Optional first message", text: Binding {
                        voice.preview(text)
                    } set: { if !voice.active { text = $0 } }, lines: 3...10, attachments: input)
                        .disabled(voice.active)
                        .accessibilityIdentifier("fork message")
                    if !files.isEmpty { AttachmentStrip(files: $files) }
                    AttachButton(input: input, showsTitle: true)
                        .disabled(voice.active)
                    DictationControls(voice: voice, draft: $text, showsTitle: true)
                } footer: {
                    if isForking {
                        Label { Text("Forking on your Mac") } icon: { ProgressView() }
                    } else if let problem = voice.problem ?? problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(isForking)
            .navigationTitle(target.turn == nil ? "Fork Session" : "Fork from Here")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        voice.cancel()
                        dismiss()
                    }.disabled(isForking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle) {
                        if voice.active {
                            Task {
                                await voice.finish(cleanup: cleanup) { complete in
                                    text = voice.preview(text)
                                    if complete { fork() }
                                }
                            }
                        } else { fork() }
                    }
                    .disabled(!canFork)
                    .accessibilityIdentifier("confirm fork")
                }
            }
        }
        .modelPicker(isPresented: $isPicking, choice: choice) { new in
            choice = new
            return nil
        }
        .interactiveDismissDisabled(voice.active || isForking || !text.isEmpty || !files.isEmpty)
    }

    private func fork() {
        voice.problem = nil
        isForking = true
        problem = nil
        let delta = ForkTarget.modelDelta(from: target.choice, to: choice)
        Task {
            let reply = await gateway.fork(
                target.session, from: target.turn, sending: text, attaching: files, on: delta)
            isForking = false
            if let error = reply.error {
                problem = error
                // The fork exists even if tuning or sending failed: open it and keep the draft.
                guard let session = reply.session else { return }
                let key = gateway.key(session)
                if hasMessage {
                    gateway.drafts[key] = text
                    gateway.attachments[key] = files
                } else if let draft = reply.draft, !draft.isEmpty {
                    gateway.drafts[key] = draft
                }
                gateway.problems[key] = error
                onFork(session)
            } else if let session = reply.session {
                if let draft = reply.draft, !draft.isEmpty, !hasMessage {
                    gateway.drafts[gateway.key(session)] = draft
                }
                onFork(session)
            }
        }
    }
}
