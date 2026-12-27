import SwiftUI

/// The message box under a session, with a stop button while it works.
struct Composer: View {
    let session: String
    let isWorking: Bool
    /// Nothing can be sent any more, but what was typed stays to be copied.
    let hasEnded: Bool
    /// What it runs on, once known.
    let choice: ModelChoice?

    @Environment(Gateway.self) private var gateway
    @State private var isSending = false

    private var problem: String? {
        get { gateway.problems[session] }
        nonmutating set { gateway.problems[session] = newValue }
    }

    private var draft: String {
        get { gateway.drafts[session] ?? "" }
        nonmutating set { gateway.drafts[session] = newValue }
    }

    private var isEmpty: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 10) {
                TextField(
                    isWorking ? "Add to this turn" : "Message",
                    text: Binding { draft } set: { draft = $0 }, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...8)
                    .accessibilityIdentifier("message")
                HStack(spacing: 10) {
                    if let choice, !hasEnded {
                        ModelPill(choice: choice, onChange: change)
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
                        Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                            .disabled(isEmpty || isSending || hasEnded)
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

    /// Send only what differs: the model as it is would drop a team it came from.
    private func change(to new: ModelChoice) async -> String? {
        await gateway.tune(session, to: ModelChoice(
            model: new.model == choice?.model ? "" : new.model, effort: new.effort))
    }

    private func send() {
        let text = draft
        isSending = true
        Task {
            problem = await gateway.send(text, to: session)
            // Kept if it failed, and so is anything typed since.
            if problem == nil, draft == text { draft = "" }
            isSending = false
        }
    }
}
