import Foundation

/// A stretch of a side answer: what the model wrote, or a message the user sent while it ran.
/// The host keeps both in one Markdown text, each message quoted where the model got it
/// (`quoted_steer` in `pcode/aside.py`), which is all a saved thread has to tell them apart by.
struct BtwAnswerPart: Equatable, Sendable {
    let text: String
    let isFromUser: Bool
    /// Where it lies in the answer, in characters.
    let range: Range<Int>

    private static let marker = "> **You:** "

    var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    /// The run of backticks or tildes `line` opens a code block with, perhaps as a list item.
    private static func openingFence(_ line: Substring) -> Substring? {
        guard let match = line.prefixMatch(of: /\s*(?:(?:[-*+]|\d+[.)])\s+)*(`{3,}|~{3,})/) else { return nil }
        // Backticks again on the same line make it inline code.
        if match.1.first == "`", line[match.range.upperBound...].contains("`") { return nil }
        return match.1
    }

    private static func closes(_ fence: Substring, _ line: Substring) -> Bool {
        let content = line.trimmingCharacters(in: .whitespaces)
        return content.hasPrefix(fence) && content.allSatisfy { $0 == fence.first }
    }

    static func parts(of answer: String) -> [BtwAnswerPart] {
        guard answer.contains(marker) else {
            return [BtwAnswerPart(text: answer, isFromUser: false, range: 0..<answer.count)]
        }
        let lines = answer.split(separator: "\n", omittingEmptySubsequences: false)
        var parts: [BtwAnswerPart] = []
        var written = ""
        var offset = 0
        // The open code fence, where the same words are only an example.
        var fence: Substring?
        func endWritten() {
            guard !written.isEmpty else { return }
            parts.append(BtwAnswerPart(text: written, isFromUser: false, range: (offset - written.count)..<offset))
            written = ""
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if fence == nil, line.hasPrefix(marker), index == 0 || lines[index - 1].isEmpty {
                endWritten()
                let quote = lines[index...].prefix { $0.hasPrefix(">") }
                let message = [line.dropFirst(marker.count)]
                    + quote.dropFirst().map { $0.dropFirst($0.hasPrefix("> ") ? 2 : 1) }
                let end = offset + quote.reduce(0) { $0 + $1.count } + quote.count - 1
                parts.append(BtwAnswerPart(
                    text: message.joined(separator: "\n"), isFromUser: true, range: offset..<end))
                offset = end
                index = quote.endIndex
                // The line break that ends the quote opens what follows.
                if index < lines.count { written = "\n"; offset += 1 }
                continue
            }
            if let open = fence {
                if closes(open, line) { fence = nil }
            } else {
                fence = openingFence(line)
            }
            index += 1
            let text = String(line) + (index < lines.count ? "\n" : "")
            written += text
            offset += text.count
        }
        endWritten()
        return parts
    }
}

/// Shared `/btw` text helpers for macOS and iOS.
enum BtwText {
    /// First non-empty line, trimmed and capped to `maxLength` characters.
    static func excerpt(_ text: String, maxLength: Int = 80) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .first(where: { !$0.allSatisfy(\.isWhitespace) })
            .map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > maxLength, maxLength > 1 else { return trimmed }
        return String(trimmed.prefix(maxLength - 1)) + "…"
    }

    /// Recognizes `/btw` or `/side` at the start of a composer message (bare or with argument).
    static func parsePrefix(_ text: String) -> (isBtw: Bool, argument: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "") }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let first = parts.first else { return (false, "") }
        let cmd = String(first).lowercased()
        guard cmd == "/btw" || cmd == "/side" else { return (false, text) }
        let rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (true, rest)
    }

    /// Reference line for "Reference in new session", matching `ComposerSession.btwReference`.
    static func reference(conversation: String, question: String, recordedTurnIDs: [String]) -> String? {
        guard !conversation.isEmpty, !recordedTurnIDs.isEmpty else { return nil }
        let ids = recordedTurnIDs.map { "`\($0)`" }.joined(separator: ", ")
        return "> Side thread “\(excerpt(question))” from session `\(conversation)`. "
            + "Read it first with `read_session`, \(recordedTurnIDs.count == 1 ? "turn" : "turns in order") \(ids)."
    }
}
