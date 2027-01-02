import SwiftUI

/// The message box under a session, with a stop button while it works.
struct Composer: View {
    let session: String
    let isWorking: Bool
    /// Nothing can be sent any more, but what was typed stays to be copied.
    let hasEnded: Bool
    /// What it runs on, once known.
    let choice: ModelChoice?
    let isTyping: Binding<Bool>
    var isDictating: Binding<Bool>? = nil
    /// Handles `/btw` or `/side` typed in the main composer when the Mac supports side threads.
    var onSideCommand: ((String, [Attachment], [MessageQuote]) -> Void)? = nil
    let onSent: () -> Void

    @Environment(Gateway.self) private var gateway
    @State private var voice = VoiceDraft()
    @AppStorage(SpeechSettingKey.cleanup) private var cleanup = true
    @State private var isAttaching = false

    private var problem: String? {
        get { gateway.problems[gateway.key(session)] }
        nonmutating set { gateway.problems[gateway.key(session)] = newValue }
    }

    private var draft: String {
        get { gateway.drafts[gateway.key(session)] ?? "" }
        nonmutating set { gateway.drafts[gateway.key(session)] = newValue }
    }

    private var attachments: [Attachment] {
        get { gateway.attachments[gateway.key(session)] ?? [] }
        nonmutating set { gateway.attachments[gateway.key(session)] = newValue }
    }

    private var quotes: [MessageQuote] {
        get { gateway.quotes[gateway.key(session)] ?? [] }
        nonmutating set { gateway.quotes[gateway.key(session)] = newValue }
    }

    private var isEmpty: Bool {
        attachments.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var promptEdit: PromptEdit? { gateway.promptEdit(for: session) }
    private var isSubmittingEdit: Bool { gateway.isSubmittingEdit(for: session) }

    private var sideCommand: (isBtw: Bool, argument: String) {
        guard gateway.hasAsides, promptEdit == nil, onSideCommand != nil else { return (false, "") }
        return BtwText.parsePrefix(draft)
    }

    private var placeholder: String {
        if promptEdit != nil { return "Edit message" }
        return isWorking ? "Add to this turn" : "Message"
    }

    var body: some View {
        let input = AttachmentInput(
            files: Binding { attachments } set: { attachments = $0 },
            problem: Binding { problem } set: { problem = $0 }, isLoading: $isAttaching, limit: gateway.uploadLimit)
        VStack(alignment: .leading, spacing: 6) {
            if let problem = voice.problem ?? problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 10) {
                if promptEdit != nil {
                    PromptEditBanner(isWorking: isWorking) {
                        voice.cancel()
                        gateway.cancelEdit(in: session)
                    }
                } else if sideCommand.isBtw {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.sideThread)
                        Text(sideCommand.argument.isEmpty
                            ? "Opens side thread beside this chat"
                            : "Side question — won't interrupt main")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.sideThread.opacity(0.12), in: .rect(cornerRadius: 10))
                }
                if !quotes.isEmpty {
                    QuoteStrip(quotes: Binding { quotes } set: { quotes = $0 })
                }
                if !attachments.isEmpty {
                    AttachmentStrip(files: Binding { attachments } set: { attachments = $0 })
                }
                MessageField(
                    placeholder: placeholder,
                    text: Binding { voice.preview(draft) } set: { if !voice.active { draft = $0 } },
                    lines: 1...8, attachments: hasEnded ? nil : input, focus: isTyping)
                    .disabled(voice.active)
                    .accessibilityIdentifier("message")
                HStack(spacing: 10) {
                    if !hasEnded && !voice.active {
                        AttachButton(input: input)
                    }
                    if let choice, !hasEnded && !voice.active {
                        ModelPill(choice: choice) { new in
                            // Naming the model again would drop a team it came from.
                            await gateway.tune(session, to: ModelChoice(
                                model: new.model == choice.model ? "" : new.model, effort: new.effort))
                        }
                        // The Mac has no session to change yet.
                        .disabled(gateway.launches.contains { $0.id == session })
                    }
                    if !voice.active { Spacer(minLength: 0) }
                    if !hasEnded {
                        DictationControls(voice: voice, draft: Binding { draft } set: { draft = $0 })
                    }
                    // On the buttons alone: the pill's sheet would inherit the font too.
                    Group {
                        if isWorking && !voice.active {
                            Button("Stop", systemImage: "stop.circle.fill") {
                                Task { problem = await gateway.stop(session) }
                            }
                            .tint(.red)
                        }
                        // Without a connection too: it goes once there is one.
                        if isSubmittingEdit {
                            ProgressView()
                                .frame(width: 30, height: 30)
                        } else {
                            Button(voice.active ? "Finish and send" : "Send", systemImage: "arrow.up.circle.fill") {
                                if voice.active {
                                    Task {
                                        await voice.finish(cleanup: cleanup) { complete in
                                            draft = voice.preview(draft)
                                            if complete { send() }
                                        }
                                    }
                                } else { send() }
                            }
                            .tint(sideCommand.isBtw ? Color.sideThread : nil)
                            .keyboardShortcut(isTyping.wrappedValue ? KeyboardShortcut(.return, modifiers: .command) : nil)
                            .disabled((voice.active ? !voice.listening : isEmpty) || isAttaching || hasEnded)
                        }
                    }
                    .labelStyle(.iconOnly)
                    .font(.title)
                }
            }
            .padding(.leading, 14)
            .padding([.trailing, .bottom], 8)
            .padding(.top, 12)
            // It floats over the conversation, as the buttons at the top do. A bar behind it
            // would end in a straight edge on the keyboard's round corners.
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: promptEdit?.turn) { voice.cancel() }
        .onChange(of: voice.active, initial: true) { _, active in
            isDictating?.wrappedValue = active
        }
    }

    private func send() {
        voice.problem = nil
        if promptEdit != nil {
            Task {
                if await gateway.submitEdit(in: session) { onSent() }
            }
        } else if sideCommand.isBtw, let onSideCommand {
            let argument = sideCommand.argument
            let movedQuotes = quotes
            let movedAttachments = attachments
            draft = ""
            quotes = []
            attachments = []
            onSideCommand(argument, movedAttachments, movedQuotes)
        } else {
            gateway.sendDraft(to: session)
            onSent()
        }
    }
}

private struct PromptEditBanner: View {
    let isWorking: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Editing prompt")
                    .font(.caption.weight(.semibold))
                Text(isWorking
                    ? "Sending stops this turn and branches from here"
                    : "Sending branches from here")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button("Cancel Edit", systemImage: "xmark.circle.fill", action: cancel)
                .labelStyle(.iconOnly)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(.rect)
                .buttonStyle(.plain)
                .padding(.trailing, -6)
                .accessibilityIdentifier("cancel edit")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 12))
    }
}
