import SwiftUI

/// Transcript text picked with "Add to Message", or a memory being asked about, kept above
/// the editor until the next message takes it along.
struct ComposerQuote: Identifiable, Equatable {
    /// What the text was selected from.
    enum Origin: Equatable, CaseIterable {
        case reply, prompt, activity, mixed, memory

        /// How the model is told of it, without and with the prompt whose turn it is in.
        fileprivate var words: (alone: String, beforeTurn: String) {
            switch self {
            case .reply: return ("your earlier reply", "your reply to")
            case .prompt: return ("my earlier message", "my earlier message")
            case .activity: return ("your earlier work", "your work on")
            case .mixed: return ("earlier in this conversation", "the conversation from")
            case .memory: return ("the memories agents keep", "the memories agents keep, saved during")
            }
        }
    }

    /// Most quoted text one message takes, shared by its quotes. A compaction keeps 6,000
    /// characters of a message, so the question, quotes and where they came from outlast one.
    static let maxCharacters = 4_000
    static let maxExcerpt = 80

    let id = UUID()
    let text: String
    let origin: Origin
    /// The prompt whose turn the text is in, shortened; empty when there is none.
    let turnPrompt: String
    /// A picture that goes with it, named in the draft like a pasted one.
    var picture: URL?

    /// Nil when `text` is blank.
    init?(text: String, origin: Origin, turnPrompt: String = "") {
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.text = trimmed
        self.origin = origin
        let firstLine = turnPrompt.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        self.turnPrompt = firstLine.count > Self.maxExcerpt
            ? firstLine.prefix(Self.maxExcerpt).trimmingCharacters(in: .whitespaces) + "…" : firstLine
    }

    /// `quoted` lines with the middle left out past `limit` characters, every line still quoted.
    private static func clipped(_ quoted: String, to limit: Int) -> String {
        guard quoted.count > limit else { return quoted }
        let half = limit / 2
        let left = quoted.count - 2 * half
        // Cut between two lines, neither a blank line nor a second `>` may be left at the join.
        var head = quoted.prefix(half)
        while head.last?.isNewline == true { head.removeLast() }
        var tail = quoted.suffix(half)
        if tail.hasPrefix("> ") { tail.removeFirst(2) }
        return "\(head)\n> [… \(left) characters left out …]\n> \(tail)"
    }

    /// Where it came from, for the row above the editor.
    var label: String {
        let of = turnPrompt.isEmpty ? "" : ": \(PromptImages.displayText(turnPrompt))"
        switch origin {
        case .reply: return "From the reply to" + (turnPrompt.isEmpty ? " an earlier message" : of)
        case .prompt: return "From your message" + of
        case .activity: return "From the work on" + (turnPrompt.isEmpty ? " an earlier message" : of)
        case .mixed: return "From the conversation" + of
        case .memory: return "From memory" + of
        }
    }

    /// The text on one line, for a preview.
    var singleLine: String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The rule beside a quote.
    static func bar(_ accent: Color) -> some View {
        RoundedRectangle(cornerRadius: 1.5).fill(accent.opacity(0.8)).frame(width: 3)
    }

    /// Where it came from, as the model reads it. In words, so it still says which text is
    /// meant once a compaction has replaced the text itself.
    private var source: String {
        let words = origin.words
        return turnPrompt.isEmpty ? words.alone : "\(words.beforeTurn) “\(turnPrompt)”"
    }

    /// What the header line `prompt(_:about:)` puts over a quote says, or nil for any other line.
    static func source(fromHeader line: Substring) -> (origin: Origin, turnPrompt: String)? {
        guard line.hasPrefix("> From "), line.hasSuffix(":") else { return nil }
        let source = line.dropFirst("> From ".count).dropLast()
        for origin in Origin.allCases {
            let words = origin.words
            if source == words.alone { return (origin, "") }
            let opening = words.beforeTurn + " “"
            if source.hasPrefix(opening), source.hasSuffix("”") {
                return (origin, String(source.dropFirst(opening.count).dropLast()))
            }
        }
        return nil
    }

    /// `question` followed by what it is about. The question leads, so titles, the
    /// conversation tree and a `/btw` command read as they would without a quote. All the
    /// rest is quoted lines, where the host looks for no `$model`, `+effort` or image.
    static func prompt(_ question: String, about quotes: [ComposerQuote]) -> String {
        let blocks = quotes.map { quote in
            let lines = quote.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { $0.isEmpty ? ">" : "> \($0)" }
                .joined(separator: "\n")
            return "> From \(quote.source):\n>\n" + clipped(lines, to: maxCharacters / quotes.count)
        }
        return ([question.trimmingCharacters(in: .whitespacesAndNewlines)] + blocks).joined(separator: "\n\n")
    }
}

extension ComposerSession {
    /// Put `quote` above the editor and the caret in it, ready for the question.
    func addQuote(_ quote: ComposerQuote) {
        if !quotes.contains(where: { $0.text == quote.text }) { quotes.append(quote) }
        if let picture = quote.picture, let textView, !textView.images.contains(where: { $0.file == picture }) {
            _ = insertPasted(
                [.init(reference: PastedImage.reference(picture), savedPath: picture, unsendable: nil)], into: textView)
        }
        // The docked sub-agents tray hides the composer, quote and all.
        if let overview = mountedOverview {
            MainActor.assumeIsolated {
                if overview.hidesComposerWhenDocked { overview.setComposerVisibleWhileDocked(true) }
            }
        }
        focus()
    }

    /// True, with a word on why, while quotes are attached: they are this session's own
    /// ("your reply to…"), so a message for several sessions can't take them.
    func quotesKeepDraftHere() -> Bool {
        guard !quotes.isEmpty else { return false }
        showToast("The quote is from this session. Remove it to send to every one.")
        return true
    }

    /// Whether `text` is sent as words for a model. A shell line or any command but a
    /// `/btw` question would misread the quotes, so they wait above the editor.
    static func canCarryQuotes(_ text: String, catalog: CommandCatalog) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A lone `!` too: with lines after it, it would run them.
        if text.hasPrefix("!") || isBareBtw(text) { return false }
        return !text.hasPrefix("/") || isBtwCommand(text) || isPathPrompt(text, catalog: catalog)
    }
}

/// The quotes the next message asks about, above the editor.
struct ComposerQuoteList: View {
    let quotes: [ComposerQuote]
    let accent: Color
    let onRemove: (ComposerQuote) -> Void
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    /// Rows shown at once; the rest scroll.
    private static let maxHeight: CGFloat = 150

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .frame(maxHeight: Self.maxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        VStack(spacing: 4) {
            ForEach(quotes) { quote in row(quote) }
        }
    }

    private func row(_ quote: ComposerQuote) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ComposerQuote.bar(accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(quote.label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(surfaceColors.foreground.opacity(0.5))
                    .lineLimit(1)
                Text(quote.singleLine)
                    .font(.system(size: 12))
                    .foregroundStyle(surfaceColors.foreground.opacity(0.85))
                    .lineLimit(2)
            }
            .help(quote.text)
            Spacer(minLength: 4)
            Button {
                onRemove(quote)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(surfaceColors.foreground.opacity(0.55))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove quote")
            .accessibilityLabel("Remove quote")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(surfaceColors.foreground.opacity(0.06)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quote")
    }
}
