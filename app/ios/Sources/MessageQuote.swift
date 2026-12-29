import SwiftUI

/// Use the headers and size budget understood by ComposerQuote on the Mac.
struct MessageQuote: Identifiable, Equatable {
    enum Source: String {
        case reply = "your earlier reply"
        case prompt = "my earlier message"
        case activity = "your earlier work"
    }

    let id = UUID()
    let text: String
    let source: Source

    init?(_ selection: String, from source: Source) {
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
            parts.append("> From \(quote.source.rawValue):\n>\n" + lines.joined(separator: "\n"))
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
                        Text(quote.text).font(.subheadline).lineLimit(2)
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
