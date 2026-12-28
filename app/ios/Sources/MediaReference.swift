import Foundation

/// A file on the Mac that an answer shows: `![caption](/path)`.
struct MediaReference: Equatable {
    /// Plain text, without the Markdown it may be written with.
    let caption: String
    /// Exactly as written, which is what the Mac knows it by.
    let path: String
    /// All of it, to show as text when the file can't be.
    let source: String

    /// `mobile_files.py` has the same two, tested against the same cases
    /// (`tests/data/media_cases.json`).
    private static let code = try! NSRegularExpression(pattern: #"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)"#)
    private static let image = try! NSRegularExpression(pattern: #"(?<!\\)!\[((?:[^\[\]\\]|\\.|\[[^\[\]]*\])*)\]"#
        + #"\([ \t]*(?:<([^<>]+)>|([^\s<>()]+(?:\([^\s()]*\)[^\s()]*)*))"#
        + #"(?:[ \t]+(?:"[^"]*"|'[^']*'))?[ \t]*\)"#)
    /// The start of one at the end of a text: the same, broken off at any point.
    private static let start = try! NSRegularExpression(pattern: #"(?<!\S)!$|"#
        + #"(?<!\\)!\[(?:[^\[\]\\]|\\.|\[[^\[\]]*\])*(?:\\|\[[^\[\]]*|\](?:\([ \t]*(?:<[^<>]*"#
        + #"|[^\s<>()]*(?:\([^\s()]*\)[^\s()]*)*(?:\([^\s()]*)?"#
        + #"|(?:<[^<>]+>|[^\s<>()]+(?:\([^\s()]*\)[^\s()]*)*)(?:[ \t]+(?:"[^"]*"?|'[^']*'?)?)?[ \t]*)?)?)?$"#)

    /// The files `line` shows, and where.
    static func all(in line: String) -> [(range: Range<String.Index>, reference: MediaReference)] {
        guard line.contains("![") else { return [] }
        // As many characters as before, so places in it are places in `line`.
        let blanked = NSMutableString(string: line)
        for span in code.matches(in: line, range: NSRange(location: 0, length: blanked.length)) {
            blanked.replaceCharacters(in: span.range, with: String(repeating: " ", count: span.range.length))
        }
        let text = blanked as String
        return image.matches(in: text, range: NSRange(location: 0, length: blanked.length)).compactMap { match in
            func part(_ index: Int) -> String? { Range(match.range(at: index), in: line).map { String(line[$0]) } }
            guard let range = Range(match.range, in: line), let path = part(2) ?? part(3),
                  ["/", "~/", "file:///"].contains(where: path.hasPrefix), !path.hasPrefix("//") else { return nil }
            let caption = String(MarkdownText.inline(part(1) ?? "").characters)
            return (range, MediaReference(caption: caption, path: path, source: String(line[range])))
        }
    }

    /// The files `line` shows when it holds nothing else.
    static func alone(on line: String) -> [MediaReference]? {
        let found = all(in: line)
        guard !found.isEmpty else { return nil }
        var rest = line
        for (range, _) in found.reversed() { rest.removeSubrange(range) }
        // A backslash at the end asks for a line break.
        return rest.allSatisfy { $0.isWhitespace || $0 == "\\" } ? found.map(\.reference) : nil
    }

    /// `text` without the files it ends with, and every file it shows. One in the middle of a
    /// sentence leaves its caption there.
    static func split(_ text: String) -> (text: String, files: [MediaReference]) {
        let found = all(in: text)
        var rest = text[...]
        for (range, _) in found.reversed() where text[range.upperBound..<rest.endIndex].allSatisfy(\.isWhitespace) {
            rest = text[..<range.lowerBound]
        }
        return (rest.trimmingCharacters(in: .whitespaces), found.map(\.reference))
    }

    /// `line` without a link at its end that is still being written: half a path is no use to
    /// read, and it goes once the rest is there.
    static func withoutUnfinished(_ line: String) -> String {
        guard line.contains("!"),
              let match = start.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range, in: line) else { return line }
        return String(line[..<range.lowerBound])
    }
}
