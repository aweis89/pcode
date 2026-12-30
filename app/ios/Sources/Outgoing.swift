import SwiftUI

/// A message on its way to a session, shown in the conversation from the moment it is sent.
struct Outgoing: Identifiable, Equatable {
    enum State: Equatable {
        /// For the ones before it, or for a connection.
        case waiting
        case sending
        /// The Mac has it, and is about to show it in the conversation.
        case sent
        case failed(String)
    }

    let id = UUID()
    let text: String
    let files: [Attachment]
    /// The computer it is for: another can be connected by the time it goes.
    let server: UUID?
    /// Keep these separate so Edit can put them back above the draft.
    var quotes: [MessageQuote] = []
    /// The `ask_user` question this outgoing reply answers, if any.
    var questionID: String? = nil
    /// The message a session starts with. It is looked for among the prompts alone: it would be
    /// seen to change if the Mac's copy, waiting for the session to take it, took its place.
    var opens = false
    var prompt: String { MessageQuote.prompt(text, about: quotes) }
    var state = State.waiting
    /// What went to the Mac, with its files named.
    var message: String?
    /// How often the conversation had it before. Nil if it wasn't open to tell.
    var shownBefore: Int?

    /// Whether the conversation shows it by now, so that it isn't there twice.
    func isShown(in transcript: Transcript?) -> Bool {
        guard let message, let shownBefore, let transcript, transcript.isLoaded else { return false }
        // An older prompt can say the same, in a fork of a conversation that wasn't open here.
        if opens, case .failed = state { return false }
        return transcript.count(of: message, waiting: !opens) > shownBefore
    }
}

extension Transcript {
    /// How many of its messages, those `waiting` too, say `message`.
    func count(of message: String, waiting: Bool = true) -> Int {
        let said = rows.lazy.filter { $0.kind == "prompt" }.map(\.text) + (waiting ? queued : [])
        let wanted = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return said.count { $0.trimmingCharacters(in: .whitespacesAndNewlines) == wanted }
    }
}

/// A message not in the conversation yet, with what is keeping it.
struct OutgoingBubble: View {
    let item: Outgoing
    /// Why it isn't on its way, if it isn't.
    let hold: String?
    var isFirst = false
    let retry: () -> Void
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !item.files.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.files.prefix(4)) { AttachmentTile(file: $0) }
                    if item.files.count > 4 {
                        Text("+\(item.files.count - 4)").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .opacity(isSettled ? 1 : 0.6)
            }
            if !item.prompt.isEmpty { PromptBubble(text: item.prompt).opacity(isSettled ? 1 : 0.6) }
            Group {
                if case .failed(let problem) = item.state {
                    Label("Not sent. \(problem)", systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                    HStack(spacing: 20) {
                        Button("Edit", action: edit)
                        Button("Try Again", action: retry).fontWeight(.semibold)
                    }
                    .frame(minHeight: 32)
                } else if item.state == .waiting, let hold {
                    Text(hold).foregroundStyle(.secondary)
                    Button("Edit", action: edit).frame(minHeight: 32)
                } else if !item.opens {
                    Text("Sending").foregroundStyle(.secondary).accessibilityIdentifier("sending")
                }
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, isFirst ? 0 : item.opens ? 20 : 14)
    }

    /// The line under a first message says what is going on, so it looks as it will stay.
    private var isSettled: Bool { isFailed || item.opens }
    private var isFailed: Bool { if case .failed = item.state { true } else { false } }
}
