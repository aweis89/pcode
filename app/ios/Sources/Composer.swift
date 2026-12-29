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
    let isTyping: FocusState<Bool>.Binding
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
                }
                TextField(
                    isWorking ? "Add to this turn" : "Message",
                    text: Binding { draft } set: { draft = $0 }, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...8)
                    .focused(isTyping)
                    .accessibilityIdentifier("message")
                HStack(spacing: 10) {
                    if !hasEnded {
                        AttachButton(
                            files: Binding { attachments } set: { attachments = $0 },
                            problem: Binding { problem } set: { problem = $0 }, isLoading: $isAttaching)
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
                        // Without a connection too: it goes once there is one.
                        Button("Send", systemImage: "arrow.up.circle.fill") {
                            gateway.sendDraft(to: session)
                            onSent()
                        }
                        .disabled(isEmpty || isAttaching || hasEnded)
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
}
