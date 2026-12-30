import Foundation

/// Whether a session's last message left the user a question in plain text, as
/// `src/pcode/closing_question.py` decides for phones. `ask_user` flags its session itself.
enum ClosingQuestion {
    /// The last message is near the end of a journal, after at most a few small records.
    private static let tailBytes: UInt64 = 256 * 1024
    private static let fence = regex("^\\s*```.*?(?:^\\s*```|\\z)", [.dotMatchesLineSeparators, .anchorsMatchLines])
    private static let code = regex("`[^`\\n]*`")
    private static let gap = regex("\\n\\s*\\n")
    private static let listItem = regex("^\\s*(?:[-*+]|\\d+[.)])\\s")
    /// A mark inside a link or a word (`?page=2`) ends nothing.
    private static let question = regex("[?？][\"'”’»)\\]*_]*(?:\\s|$)")

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// Whether `text` closes with a question: in its last paragraph, or above the choices
    /// listed under one.
    static func ends(_ text: String) -> Bool {
        var text = text
        for part in [fence, code] { text = replacing(part, in: text, with: "") }
        let paragraphs = replacing(gap, in: text, with: "\u{0}").split(separator: "\u{0}").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for paragraph in paragraphs.reversed() {
            if matches(question, paragraph) { return true }
            if !matches(listItem, paragraph) { return false }
        }
        return false
    }

    static func ends(sessionID: String, root: URL = SessionInfo.root) -> Bool {
        let file = root.appendingPathComponent(sessionID, isDirectory: true).appendingPathComponent("transcript.jsonl")
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: size > tailBytes ? size - tailBytes : 0)) != nil,
              let tail = try? handle.readToEnd() else { return false }
        let mark = Data("\"Message\"".utf8)
        for line in tail.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: mark) != nil {
            // The first line may be cut off by the start of the tail.
            guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  record["kind"] as? String == "Message",
                  (record["parent_call_id"] as? String ?? "").isEmpty else { continue }
            return ends(record["markdown"] as? String ?? "")
        }
        return false
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func replacing(_ regex: NSRegularExpression, in text: String, with new: String) -> String {
        regex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: new)
    }
}
