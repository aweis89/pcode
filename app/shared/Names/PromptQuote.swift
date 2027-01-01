import Foundation

/// A passage quoted under a sent prompt by "Add to Message", shared by Mac and iOS so both
/// tell the model where it is from, and read it back to draw, in the same words.
struct PromptQuote: Equatable {
    /// What the text was selected from.
    enum Origin: Equatable, CaseIterable {
        case reply, prompt, activity, mixed, memory, file

        /// How the model is told of it, without and with the prompt whose turn it is in.
        fileprivate var words: (alone: String, beforeTurn: String) {
            switch self {
            case .reply: return ("your earlier reply", "your reply to")
            case .prompt: return ("my earlier message", "my earlier message")
            case .activity: return ("your earlier work", "your work on")
            case .mixed: return ("earlier in this conversation", "the conversation from")
            case .memory: return ("the memories agents keep", "the memories agents keep, saved during")
            case .file: return ("a file in the project", "a file in the project, opened during")
            }
        }

        /// The line over a quote, as the model reads it. In words, so it still says which text
        /// is meant once a compaction has replaced the text itself.
        func header(turnPrompt: String = "") -> String {
            let source = turnPrompt.isEmpty ? words.alone : "\(words.beforeTurn) “\(turnPrompt)”"
            return "> From \(source):"
        }

        /// The same for the user.
        func label(turnPrompt: String = "") -> String {
            let of = turnPrompt.isEmpty ? "" : ": \(turnPrompt)"
            switch self {
            case .reply: return "From the reply to" + (turnPrompt.isEmpty ? " an earlier message" : of)
            case .prompt: return "From your message" + of
            case .activity: return "From the work on" + (turnPrompt.isEmpty ? " an earlier message" : of)
            case .mixed: return "From the conversation" + of
            case .memory: return "From memory" + of
            case .file: return "From a file" + of
            }
        }
    }

    enum Part: Equatable {
        case text(String)
        case quote(PromptQuote)
    }

    let text: String
    let origin: Origin
    /// The prompt whose turn the text is in, shortened; empty when there is none.
    let turnPrompt: String

    /// What a `header` line says, or nil for any other line.
    private static func source(fromHeader line: Substring) -> (origin: Origin, turnPrompt: String)? {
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

    /// The parts of `prompt` in wire order, or nil when it carries no quote. Only what
    /// "Add to Message" writes counts: a `>` the user typed stays as typed.
    static func parts(of prompt: String) -> [Part]? {
        guard prompt.contains("> From ") else { return nil }
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        var parts: [Part] = []
        var typed: [Substring] = []
        var hasQuote = false

        func flushTyped() {
            let text = typed.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { parts.append(.text(text)) }
            typed.removeAll()
        }

        var index = 0
        while index < lines.count {
            let startsBlock = index == 0 || lines[index - 1].isEmpty
            if startsBlock, index + 2 < lines.count, lines[index + 1] == ">",
               let source = source(fromHeader: lines[index])
            {
                let quoted = lines[(index + 2)...].prefix { $0 == ">" || $0.hasPrefix("> ") }
                let text = quoted.map { $0.dropFirst(2) }.joined(separator: "\n").trimmingCharacters(in: .newlines)
                if !text.allSatisfy(\.isWhitespace) {
                    flushTyped()
                    parts.append(.quote(PromptQuote(text: text, origin: source.origin, turnPrompt: source.turnPrompt)))
                    hasQuote = true
                    index = quoted.endIndex
                    continue
                }
            }
            typed.append(lines[index])
            index += 1
        }
        flushTyped()
        return hasQuote ? parts : nil
    }

    /// `prompt`'s quotes apart from the text the user typed, or nil when it carries no quote.
    static func split(of prompt: String) -> (quotes: [PromptQuote], text: String)? {
        guard let parts = parts(of: prompt) else { return nil }
        var quotes: [PromptQuote] = []
        var texts: [String] = []
        for part in parts {
            switch part {
            case .quote(let quote): quotes.append(quote)
            case .text(let typed): texts.append(typed)
            }
        }
        return (quotes, texts.joined(separator: "\n\n"))
    }
}
