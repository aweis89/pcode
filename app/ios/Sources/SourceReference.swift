import SwiftUI

/// A file of the project that the conversation names (`mobile_sources.py`).
struct SourceReference: Decodable, Hashable, Identifiable {
    /// What is tapped: words as they are written, or where a Markdown link leads.
    let text: String
    let path: String
    var line: Int?
    var end: Int?
    /// When it was said, in seconds.
    var at: Double?

    var id: Self { self }
    var name: String { (path as NSString).lastPathComponent }

    /// The lines it means, of a file with `count`, counted from 1.
    func lines(of count: Int) -> ClosedRange<Int>? {
        guard let line, (1...max(count, 1)).contains(line) else { return nil }
        return line...min(max(end ?? line, line), count)
    }
}

extension SourceReference {
    private enum Key: CodingKey { case text, path, line, end, at }

    /// A line that makes no sense costs only itself, not the whole conversation.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        self.init(
            text: try values.decode(String.self, forKey: .text), path: try values.decode(String.self, forKey: .path),
            line: try? values.decodeIfPresent(Int.self, forKey: .line),
            end: try? values.decodeIfPresent(Int.self, forKey: .end),
            at: try? values.decodeIfPresent(Double.self, forKey: .at))
    }

    func isSamePlace(as other: Self) -> Bool { path == other.path && line == other.line && end == other.end }

    private static let scheme = "pcode-source"

    /// Only for links within the app. What it leads to is up to the Mac, which checks the path.
    var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = "open"
        parts.queryItems = [URLQueryItem(name: "path", value: path)]
            + [("line", line.map(String.init)), ("end", end.map(String.init)), ("at", at.map { String($0) })]
                .compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        return parts.url!
    }

    init?(url: URL) {
        guard url.scheme == Self.scheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let path = value("path") else { return nil }
        self.init(
            text: path, path: path, line: value("line").flatMap { Int($0) }, end: value("end").flatMap { Int($0) },
            at: value("at").flatMap { Double($0) })
    }
}

/// What the Mac says of a file it sends.
struct SourceInfo: Decodable, Equatable {
    /// Changes with the file.
    let stamp: String
    /// Its path, to show.
    let name: String
    let modified: Double
    /// The worktree it was named in is gone, and this is the main checkout's.
    let moved: Bool
    /// The phone's copy is still right.
    var same: Bool?
    /// It is another file than the piece before was of.
    var changed: Bool?
    /// With the last piece (`CodeColors.unpacked`).
    var colors: [Int]?
}

struct SourceFile: Equatable {
    let info: SourceInfo
    let text: String
    var colors: [Int] = []

    /// Why the lines `reference` names may not be the ones that were meant.
    func caveat(for reference: SourceReference) -> String? {
        if info.moved { return "Its worktree is gone. This is the main checkout's copy." }
        // A file is saved a moment before the step that did it ends.
        if reference.line != nil, let at = reference.at, info.modified > at + 2 {
            return "This file changed since. The lines may have moved."
        }
        return nil
    }
}

struct SourceProblem: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Makes the words that name files lead to them.
struct SourceLinks: Equatable {
    private let references: [SourceReference]

    init(_ references: [SourceReference]? = nil) {
        // `src/a.py:3` before `src/a.py`, which is part of it.
        self.references = (references ?? []).sorted { $0.text.count > $1.text.count }
    }

    func applied(to text: AttributedString) -> AttributedString {
        guard !references.isEmpty else { return text }
        var result = text
        for run in text.runs {
            guard let link = run.link else { continue }
            let target = link.absoluteString
            if let reference = references.first(where: { $0.text == target || $0.text == target.removingPercentEncoding }) {
                result[run.range].link = reference.url
            }
        }
        let plain = String(text.characters)
        for reference in references where plain.contains(reference.text) {
            var rest = text.startIndex..<text.endIndex
            while let found = text[rest].range(of: reference.text) {
                if result[found].runs.allSatisfy({ $0.link == nil }), Self.isWhole(found, in: text.characters) {
                    result[found].link = reference.url
                }
                rest = found.upperBound..<text.endIndex
            }
        }
        return result
    }

    /// Whether the name at `range` is all of it, not the end or the beginning of another.
    private static func isWhole(_ range: Range<AttributedString.Index>, in text: AttributedString.CharacterView) -> Bool {
        func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" }
        if range.lowerBound > text.startIndex {
            let before = text[text.index(before: range.lowerBound)]
            if isWord(before) || "/.~@+-".contains(before) { return false }
        }
        guard range.upperBound < text.endIndex else { return true }
        let after = text[range.upperBound]
        if isWord(after) || after == "/" { return false }
        let next = text.index(after: range.upperBound)
        return !(".:-#".contains(after) && next < text.endIndex && isWord(text[next]))
    }
}

extension EnvironmentValues {
    @Entry var sourceLinks = SourceLinks()
}
