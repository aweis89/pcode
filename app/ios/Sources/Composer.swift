import SwiftUI

/// The message box under a session, with a stop button while it works.
struct Composer: View {
    let session: String
    let isWorking: Bool
    /// Nothing can be sent any more, but what was typed stays to be copied.
    let hasEnded: Bool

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
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: Binding { draft } set: { draft = $0 }, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...6)
                    .accessibilityIdentifier("message")
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20))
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
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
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
