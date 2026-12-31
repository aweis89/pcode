import Foundation

/// One answered question inside a user message sent from `ask_user`, shared by Mac and iOS
/// so both format and parse the same clean plain-text wire representation.
struct AnsweredQuestion: Equatable, Hashable, Sendable, Codable {
    static let pendingPrefix = "\n\nStill pending: "
    static let skippedText = "No preference, use your judgment"

    let header: String
    let question: String
    let picked: [String]
    let typed: String
    let skipped: Bool

    init(
        header: String = "",
        question: String,
        picked: [String] = [],
        typed: String = "",
        skipped: Bool = false
    ) {
        self.header = header
        self.question = question
        self.picked = picked
        self.typed = typed
        self.skipped = skipped
    }

    /// Plain-text summary of this answer alone (for excerpts and accessibility).
    var plainAnswer: String {
        if skipped && picked.isEmpty && typed.isEmpty { return Self.skippedText }
        return (picked + (typed.isEmpty ? [] : [typed])).joined(separator: ", ")
    }

    /// Plain-text heading line combining the optional topic header and question.
    var headingLine: String {
        header.isEmpty ? question : "\(header) · \(question)"
    }

    // MARK: - Wire format

    /// Clean plain text for the agent, session journal, and copy/paste that still round-trips
    /// losslessly into `[AnsweredQuestion]` (including single questions, topic headers,
    /// picked option pills, multi-line typed prose, and skipped answers).
    static func format(_ items: [AnsweredQuestion]) -> String {
        items.map { item in
            let cleanHeader = Self.singleLine(item.header)
            let cleanQuestion = Self.singleLine(item.question)
            let head: String
            if !cleanHeader.isEmpty && !cleanHeader.contains("]") {
                head = "[\(cleanHeader)] \(cleanQuestion)"
            } else {
                head = cleanQuestion
            }

            var lines = [head]
            if item.skipped && item.picked.isEmpty && item.typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("→ \(Self.skippedText)")
            } else {
                for option in item.picked {
                    let cleanOption = Self.singleLine(option)
                    if !cleanOption.isEmpty {
                        lines.append("→ ✓ \(cleanOption)")
                    }
                }
                let trimmedTyped = item.typed.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTyped.isEmpty {
                    let normalized = trimmedTyped.replacingOccurrences(of: "\r\n", with: "\n")
                    let parts = normalized.split(separator: "\n", omittingEmptySubsequences: false)
                    for (index, part) in parts.enumerated() {
                        if index == 0 {
                            // Escape a typed line that starts with `"✓ "` using a second space so it
                            // never collides with a picked option line (`"→ ✓ "`).
                            let prefix = part.hasPrefix("✓ ") ? "→  " : "→ "
                            lines.append("\(prefix)\(part)")
                        } else {
                            lines.append("  \(part)")
                        }
                    }
                }
            }
            return lines.joined(separator: "\n")
        }
        .joined(separator: "\n\n")
    }

    /// Parse a sent user prompt into answered questions, or `nil` for an ordinary message.
    /// Understands both the structured format from `format(_:)` and legacy multi-line
    /// `question → answer` messages already in session history.
    static func parse(_ raw: String) -> [AnsweredQuestion]? {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        while text.last == "\n" { text.removeLast() }
        guard !text.isEmpty, text.contains("→ ") else { return nil }
        // Typed continuation lines are indented. Only a separate, final line can
        // be the progress note on a partial reply.
        if let note = text.range(of: pendingPrefix, options: .backwards),
           !text[note.upperBound...].contains("\n"),
           let structured = parseStructured(String(text[..<note.lowerBound])) {
            return structured
        }
        if let structured = parseStructured(text) {
            return structured
        }
        return parseLegacy(text)
    }

    private static func parseStructured(_ text: String) -> [AnsweredQuestion]? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [[String]] = []
        var current: [String] = []
        for (idx, line) in lines.enumerated() {
            if line.isEmpty {
                guard !current.isEmpty else { return nil }
                // Preserve blank lines inside a multi-line typed answer even if trailing spaces
                // were stripped from `"  "`, as long as the next non-empty line is still indented.
                let nextNonEmpty = lines[(idx + 1)...].first { !$0.isEmpty }
                if let nextNonEmpty, nextNonEmpty.hasPrefix("  ") {
                    current.append("  ")
                } else {
                    blocks.append(current)
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { blocks.append(current) }
        guard !blocks.isEmpty else { return nil }

        var result: [AnsweredQuestion] = []
        result.reserveCapacity(blocks.count)
        var hasStructuralSignal = false

        for block in blocks {
            guard block.count >= 2 else { return nil }
            let first = block[0]
            guard !first.isEmpty, !first.hasPrefix("→ "), !first.hasPrefix("  ") else { return nil }

            let header: String
            let question: String
            if first.hasPrefix("["), let close = first.range(of: "] ") {
                let candidateHeader = String(first[first.index(after: first.startIndex)..<close.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let candidateQuestion = String(first[close.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                if !candidateHeader.isEmpty && !candidateQuestion.isEmpty {
                    header = candidateHeader
                    question = candidateQuestion
                    hasStructuralSignal = true
                } else {
                    header = ""
                    question = first
                }
            } else {
                header = ""
                question = first
            }
            if question.hasSuffix("?") { hasStructuralSignal = true }

            var picked: [String] = []
            var typedLines: [String] = []
            var readingTyped = false

            for line in block.dropFirst() {
                if line.hasPrefix("→ ✓ ") {
                    guard !readingTyped else { return nil }
                    let label = String(line.dropFirst("→ ✓ ".count))
                    guard !label.isEmpty else { return nil }
                    picked.append(label)
                    hasStructuralSignal = true
                } else if line.hasPrefix("→ ") {
                    guard !readingTyped else { return nil }
                    readingTyped = true
                    var firstTyped = String(line.dropFirst("→ ".count))
                    if firstTyped.hasPrefix(" ✓ ") {
                        firstTyped.removeFirst()
                    }
                    typedLines.append(firstTyped)
                } else if readingTyped && line.hasPrefix("  ") {
                    typedLines.append(String(line.dropFirst(2)))
                } else {
                    return nil
                }
            }

            guard !picked.isEmpty || !typedLines.isEmpty else { return nil }
            let typedRaw = typedLines.joined(separator: "\n")
            let isSkipped = picked.isEmpty && typedRaw == Self.skippedText
            if isSkipped { hasStructuralSignal = true }
            result.append(AnsweredQuestion(
                header: header,
                question: question,
                picked: picked,
                typed: isSkipped ? "" : typedRaw,
                skipped: isSkipped
            ))
        }

        guard hasStructuralSignal, !result.isEmpty else { return nil }
        return result
    }

    private static func parseLegacy(_ text: String) -> [AnsweredQuestion]? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2 else { return nil }

        var result: [AnsweredQuestion] = []
        result.reserveCapacity(lines.count)
        var hasQuestionMark = false

        for line in lines {
            guard !line.isEmpty else { return nil }
            let splitRange: Range<String.Index>
            if let qArrow = line.range(of: "? → ") {
                let arrowStart = line.index(after: qArrow.lowerBound)
                splitRange = arrowStart..<qArrow.upperBound
            } else if let arrow = line.range(of: " → ") {
                splitRange = arrow
            } else {
                return nil
            }
            let question = String(line[..<splitRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let answer = String(line[splitRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !question.isEmpty, !answer.isEmpty else { return nil }
            if question.hasSuffix("?") { hasQuestionMark = true }
            let isSkipped = answer == Self.skippedText
            result.append(AnsweredQuestion(
                header: "",
                question: question,
                picked: [],
                typed: isSkipped ? "" : answer,
                skipped: isSkipped
            ))
        }

        guard hasQuestionMark else { return nil }
        return result
    }

    private static func singleLine(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
