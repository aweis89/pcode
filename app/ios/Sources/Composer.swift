import SwiftUI

/// The message box under a session, with a stop button while it works.
struct Composer: View {
    let session: String
    let isWorking: Bool
    /// Nothing can be sent any more, but what was typed stays to be copied.
    let hasEnded: Bool
    /// What it runs on, once known.
    let choice: ModelChoice?
    @Binding var isPicking: Bool
    let onSent: () -> Void

    @Environment(Gateway.self) private var gateway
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

    private var isSending: Bool { gateway.sending.contains(gateway.key(session)) }

    private var isEmpty: Bool {
        attachments.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 10) {
                if !attachments.isEmpty {
                    AttachmentStrip(files: Binding { attachments } set: { attachments = $0 })
                        .disabled(isSending)
                }
                TextField(
                    isWorking ? "Add to this turn" : "Message",
                    text: Binding { draft } set: { draft = $0 }, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...8)
                    .accessibilityIdentifier("message")
                HStack(spacing: 10) {
                    if !hasEnded {
                        AttachButton(
                            files: Binding { attachments } set: { attachments = $0 },
                            problem: Binding { problem } set: { problem = $0 }, isLoading: $isAttaching)
                            .disabled(isSending)
                    }
                    if let choice, !hasEnded {
                        ModelPill(choice: choice, isPicking: $isPicking)
                    }
                    Spacer(minLength: 0)
                    // On the buttons alone: the pill's sheet would inherit the font too.
                    Group {
                        if isWorking {
                            Button("Stop", systemImage: "stop.circle.fill") {
                                Task { problem = await gateway.stop(session) }
                            }
                            .tint(.red)
                        }
                        if isSending, !attachments.isEmpty {
                            ProgressView().controlSize(.regular).accessibilityLabel("Sending")
                        } else {
                            Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                                .disabled(isEmpty || isSending || isAttaching || hasEnded || gateway.status != .connected)
                        }
                    }
                    .labelStyle(.iconOnly)
                    .font(.title)
                }
            }
            .padding(.leading, 14)
            .padding([.trailing, .bottom], 8)
            .padding(.top, 12)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 22))
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func send() {
        Task {
            if await gateway.sendDraft(to: session) { onSent() }
        }
    }
}
