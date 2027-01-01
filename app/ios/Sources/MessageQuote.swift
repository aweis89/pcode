import SwiftUI

/// Transcript text picked with "Add to Message", with the size budget of ComposerQuote on the Mac.
struct MessageQuote: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let source: PromptQuote.Origin

    init?(_ selection: String, from source: PromptQuote.Origin) {
        let text = selection.trimmingCharacters(in: .newlines)
        guard !text.allSatisfy(\.isWhitespace) else { return nil }
        self.text = text
        self.source = source
    }

    static func prompt(_ question: String, about quotes: [Self]) -> String {
        guard !quotes.isEmpty else { return question }
        let limit = 4_000 / quotes.count
        var parts = [question.trimmingCharacters(in: .whitespacesAndNewlines)]
        for quote in quotes {
            var text = quote.text
            if text.count > limit {
                let half = limit / 2
                text = "\(text.prefix(half))\n[… \(text.count - 2 * half) characters left out …]\n\(text.suffix(half))"
            }
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { $0.isEmpty ? ">" : "> \($0)" }
            parts.append(quote.source.header() + "\n>\n" + lines.joined(separator: "\n"))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

struct QuoteStrip: View {
    @Binding var quotes: [MessageQuote]

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(quotes) { quote in
                    HStack(spacing: 8) {
                        Capsule().fill(.tint).frame(width: 3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(quote.source.label()).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            Text(quote.text).font(.subheadline).lineLimit(2)
                        }
                        .padding(.vertical, 6)
                        Button("Remove quote", systemImage: "xmark.circle.fill") {
                            quotes.removeAll { $0.id == quote.id }
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                        .accessibilityHint(quote.text)
                    }
                    .frame(maxWidth: 270)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(.quaternary, in: .rect(cornerRadius: 6))
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}

/// A quote in a sent message: beside a bar, under a quiet line saying where it is from.
struct SentQuote: View {
    private static let foldedLines = 3

    private let text: String
    private let label: String
    @State private var isOpen = false

    init(_ quote: PromptQuote) {
        // Name files as the message itself does, not by path.
        let passage = SentMessage(quote.text)
        let unnamed = passage.files.map(\.name).filter { !passage.text.contains($0) }
        text = ([passage.text] + unnamed).filter { !$0.isEmpty }.joined(separator: "\n")
        label = quote.origin.label(turnPrompt: SentMessage(quote.turnPrompt).text)
    }

    /// About what fits in the folded lines, as in `PromptBubble`.
    private var isLong: Bool {
        text.count > 120 || text.components(separatedBy: "\n").count > Self.foldedLines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(isLong && !isOpen ? Self.foldedLines : nil)
            }
            .accessibilityElement(children: .combine)
            if isLong {
                Button(isOpen ? "Show less" : "Show more") { isOpen.toggle() }
                    .font(.caption.weight(.medium))
                    .accessibilityLabel(isOpen ? "Show less of the quote" : "Show more of the quote")
            }
        }
        .padding(.leading, 11)
        .overlay(alignment: .leading) {
            Capsule().fill(.primary.opacity(0.25)).frame(width: 3)
        }
    }
}
