import AppKit
import CryptoKit

/// Lines of a file named in a prompt, as ⌘L in the editor or a diff writes them:
/// `@src/orders.py:L4-L9`. The words stay in the text, so the model, drafts and history see what
/// they always did; the editor and the sent prompt draw a pill and show the code.
struct LineReference: Codable, Hashable {
    let path: String
    let lines: ClosedRange<Int>

    /// As it is written in a prompt.
    var text: String {
        let range = lines.count == 1 ? "L\(lines.lowerBound)" : "L\(lines.lowerBound)-L\(lines.upperBound)"
        let reference = "@\(path):\(range)"
        return path.contains(where: \.isWhitespace) ? "\"\(reference)\"" : reference
    }

    var fileName: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var numbers: String {
        lines.count == 1 ? "\(lines.lowerBound)" : "\(lines.lowerBound)–\(lines.upperBound)"
    }
    /// What stands for it on screen.
    var label: String {
        let name = fileName.count > 40 ? "\(fileName.prefix(20))…\(fileName.suffix(19))" : fileName
        return "\(name):\(numbers)"
    }
    var spokenLabel: String {
        "\(fileName), "
            + (lines.count == 1 ? "line \(lines.lowerBound)" : "lines \(lines.lowerBound) to \(lines.upperBound)")
    }

    /// The file it names, as a session in `directory` means it.
    func file(in directory: String) -> URL {
        let path = (self.path as NSString).expandingTildeInPath
        let whole = path.hasPrefix("/") ? path : (directory as NSString).appendingPathComponent(path)
        return URL(fileURLWithPath: whole, isDirectory: false).standardizedFileURL
    }

    // MARK: In a prompt

    struct Mention: Equatable {
        /// The words as written, with their quotes.
        let range: NSRange
        let reference: LineReference
        var isQuoted: Bool { reference.path.contains(where: \.isWhitespace) }
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![^\s(\[{])(?:"@([^"\n]+?):L(\d{1,9})(?:-L?(\d{1,9}))?"|@([^\s"]+?):L(\d{1,9})(?:-L?(\d{1,9}))?)(?![\w-])"#)

    /// The lines `text` names, outside the quoted lines and code blocks in it.
    static func mentions(in text: String) -> [Mention] {
        let whole = text as NSString
        guard whole.length <= PromptImages.maxLength, text.contains(":L"), text.contains("@") else { return [] }
        let all = NSRange(location: 0, length: whole.length)
        let skipped = PromptImages.unread.matches(in: text, range: all).map(\.range)
        return pattern.matches(in: text, range: all).compactMap { match in
            guard !skipped.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { return nil }
            func group(_ index: Int) -> String? {
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : whole.substring(with: range)
            }
            guard let path = group(1) ?? group(4), let start = (group(2) ?? group(5)).flatMap({ Int($0) })
            else { return nil }
            let end = (group(3) ?? group(6)).flatMap { Int($0) } ?? start
            guard min(start, end) > 0 else { return nil }
            return Mention(
                range: match.range, reference: LineReference(path: path, lines: min(start, end)...max(start, end)))
        }
    }

    /// `text`, a sent `prompt` as it is drawn, with its references as labels that open the file.
    /// Only those with their code shown below: the label leaves out the folder.
    static func label(_ text: NSMutableAttributedString, of prompt: String, color: NSColor) {
        // The quotes in `prompt` no longer look like quotes in `text`.
        let named = Set(SentLines.shown(in: prompt).map(\.reference))
        guard !named.isEmpty else { return }
        for mention in mentions(in: text.string).reversed() where named.contains(mention.reference) {
            let reference = mention.reference
            var attributes = text.attributes(at: mention.range.location, effectiveRange: nil)
            attributes[.link] = PathLink.markerURL(
                path: reference.path, startLine: reference.lines.lowerBound, endLine: reference.lines.upperBound)
            attributes[.underlineStyle] = nil
            attributes[.foregroundColor] = color
            text.replaceCharacters(
                in: mention.range, with: NSAttributedString(string: reference.label, attributes: attributes))
        }
    }
}

/// The code a reference is shown with: its lines, and a couple around them.
struct LineSnippet: Codable, Equatable {
    struct Row: Codable, Equatable {
        enum Kind: String, Codable { case plain, added, deleted, gap }
        var number: Int?
        var text: String
        var kind: Kind = .plain
        /// One of the lines meant, rather than one beside them.
        var isReferenced = false
    }

    let rows: [Row]

    /// Most referenced rows shown; the middle of a longer range is counted instead.
    private static let most = 6
    /// How far to look past blank lines for the ones around them.
    private static let reach = 5
    private static let maxLineLength = 240
    private static let maxFileBytes = 2 << 20

    /// The part of `source`, lines in order, around those marked as referenced.
    init?(around source: [Row]) {
        guard let first = source.firstIndex(where: \.isReferenced),
              let last = source.lastIndex(where: \.isReferenced) else { return nil }
        var referenced = source[first...last].filter(\.isReferenced)
        let beside = referenced.count <= 3 ? 2 : 1
        if referenced.count > Self.most {
            let hidden = referenced.count - Self.most + 1
            referenced = Array(referenced.prefix(Self.most - 2))
                + [Row(text: "\(hidden) more lines", kind: .gap, isReferenced: true)]
                + Array(referenced.suffix(1))
        }
        // Blank lines say nothing about where this is; the line numbers show what was skipped.
        func hasText(_ row: Row) -> Bool { !row.text.allSatisfy(\.isWhitespace) }
        let before = Array(source[..<first].suffix(Self.reach).filter(hasText).suffix(beside))
        let after = Array(source[(last + 1)...].prefix(Self.reach).filter(hasText).prefix(beside))
        rows = Self.outdented(before + referenced + after)
    }

    /// Read from the file as it is now, or nil when it has no such lines to show.
    init?(_ reference: LineReference, in directory: String) {
        guard let text = Self.text(of: reference.file(in: directory)) else { return nil }
        self.init(reference.lines, of: text)
    }

    static func text(of file: URL) -> String? {
        guard isReadable(file),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxFileBytes
        else { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    static func lines(of text: String) -> [Substring] {
        // Not `isNewline`: git and editors don't count a form feed as the end of a line.
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    init?(_ referenced: ClosedRange<Int>, of text: String) {
        self.init(around: Self.lines(of: text).enumerated().map { index, line in
            Row(number: index + 1, text: String(line), isReferenced: referenced.contains(index + 1))
        })
    }

    /// The lines picked in a diff, with the removed ones they replaced.
    init?(_ selection: DiffSelection, in diff: FileDiff) {
        let picked = selection.reference.lines
        let hunks = diff.hunks.map { hunk in
            hunk.lines.filter { $0.kind != .meta }.map { line in
                Row(
                    number: line.referenceLineNumber, text: line.text,
                    kind: line.kind == .added ? .added : line.kind == .deleted ? .deleted : .plain,
                    isReferenced: line.newLineNumber.map(picked.contains) ?? false)
            }
        }
        // A removed line has its old number, which may be anywhere in the new file: it is meant
        // when it touches the lines that are, or when only removed lines have these numbers.
        let onlyRemoved = !hunks.joined().contains(where: \.isReferenced)
        func isMeant(_ row: Row, beside other: Row?) -> Bool {
            row.kind == .deleted && row.number.map(picked.contains) == true
                && (onlyRemoved || other?.isReferenced == true)
        }
        var source: [Row] = []
        for var rows in hunks {
            for index in rows.indices where isMeant(rows[index], beside: index > 0 ? rows[index - 1] : nil) {
                rows[index].isReferenced = true
            }
            for index in rows.indices.reversed()
            where isMeant(rows[index], beside: index + 1 < rows.count ? rows[index + 1] : nil) {
                rows[index].isReferenced = true
            }
            // Lines from another hunk are not beside these.
            guard rows.contains(where: \.isReferenced) else { continue }
            if !source.isEmpty { source.append(Row(text: "lines not in the diff", kind: .gap, isReferenced: true)) }
            source += rows
        }
        self.init(around: source)
    }

    /// Never waits on a disk that may be asleep or gone.
    static func isReadable(_ file: URL) -> Bool {
        guard !file.path.hasPrefix("/Volumes/"), !file.path.hasPrefix("/Network/") else { return false }
        return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    /// Without the indent every line shares, so the code itself fits.
    private static func outdented(_ rows: [Row]) -> [Row] {
        let texts = rows.map { $0.text.replacingOccurrences(of: "\t", with: "    ") }
        let indent = zip(rows, texts)
            .filter { row, text in row.kind != .gap && !text.allSatisfy(\.isWhitespace) }
            .map { _, text in text.prefix { $0 == " " }.count }.min() ?? 0
        return zip(rows, texts).map { row, text in
            var row = row
            row.text = row.kind == .gap ? text : String(text.dropFirst(indent).prefix(maxLineLength))
            return row
        }
    }
}

/// A reference and its code, when that could be read.
struct ReferencedLines: Equatable {
    let reference: LineReference
    let snippet: LineSnippet?
}

/// The code each sent prompt was looking at. Kept apart from the prompt, which only names the
/// lines: the file is usually edited because of it, and may be gone by the time it is read again.
enum SentLines {
    private struct Entry: Codable {
        let prompt: String
        let reference: LineReference
        let snippet: LineSnippet
    }

    private static let key = "PcodePromptLinesSent"
    private static let maxEntries = 200
    private static var entries: [Entry] = UserDefaults.standard.data(forKey: key)
        .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []

    private static func digest(_ prompt: String) -> String {
        SHA256.hash(data: Data(prompt.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func note(_ lines: [ReferencedLines], with prompt: String) {
        let prompt = digest(prompt)
        let new = lines.compactMap { line in
            line.snippet.map { Entry(prompt: prompt, reference: line.reference, snippet: $0) }
        }
        guard !new.isEmpty else { return }
        let named = Set(new.map(\.reference))
        let kept = entries.filter { $0.prompt != prompt || !named.contains($0.reference) }
        entries = Array((kept + new).suffix(maxEntries))
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: key)
    }

    /// What each row of a transcript first showed. The same words sent again go with the code
    /// as it is by then, which must not change the earlier message.
    private static var rows: [String: (prompt: String, lines: [ReferencedLines])] = [:]

    static func shown(in prompt: String, row: String) -> [ReferencedLines] {
        if let first = rows[row], first.prompt == prompt { return first.lines }
        let lines = shown(in: prompt)
        if !lines.isEmpty { rows[row] = (prompt, lines) }
        return lines
    }

    /// The lines `prompt` was last sent with from this Mac, in order, each once.
    static func shown(in prompt: String) -> [ReferencedLines] {
        guard !entries.isEmpty else { return [] }
        let mentions = LineReference.mentions(in: prompt)
        guard !mentions.isEmpty else { return [] }
        let digest = digest(prompt)
        var seen: Set<LineReference> = []
        return mentions.map(\.reference).filter { seen.insert($0).inserted }.compactMap { reference in
            entries.last { $0.prompt == digest && $0.reference == reference }
                .map { ReferencedLines(reference: reference, snippet: $0.snippet) }
        }
    }
}
