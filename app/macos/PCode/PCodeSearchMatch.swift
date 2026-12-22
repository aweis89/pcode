import AppKit

/// One place session search found the query: a turn, and whose words matched there.
struct PCodeSearchMatch: Equatable, Sendable {
    /// Who was speaking, as `history_serve.py` reports it.
    enum Role: String, Sendable {
        case user, assistant, tool, error
    }

    let turnID: String
    let role: Role?
    let terms: PCodeSearchTerms

    /// The row of `rows` (one turn's) that best shows the match, or nil when none holds a
    /// term. More of the query wins, then the speaker the search named, then the earlier row.
    func bestRow(in rows: ArraySlice<PCodeTranscriptItem>) -> Int? {
        var best: (index: Int, score: Int)?
        for index in rows.indices {
            guard let text = Self.searchableText(of: rows[index]) else { continue }
            let found = terms.count(in: text)
            guard found > 0 else { continue }
            let score = found * 2 + (Self.role(of: rows[index]) == role ? 1 : 0)
            if score > best?.score ?? 0 { best = (index, score) }
        }
        return best?.index
    }

    private static func role(of item: PCodeTranscriptItem) -> Role? {
        switch item.payload {
        case .prompt: return .user
        case .prose, .codeBlock, .table: return .assistant
        case .tool, .diff: return .tool
        case .note(_, .error), .note(_, .resolvedError): return .error
        default: return nil
        }
    }

    /// Only what the search index covers: thinking and tool output aren't in it.
    private static func searchableText(of item: PCodeTranscriptItem) -> String? {
        switch item.payload {
        case .prompt, .prose, .codeBlock, .table, .note: return item.plainText
        case .tool(let call, _): return "\(call.name) \(call.detail) \(call.command)"
        case .diff(let diff, _): return diff.path
        default: return nil
        }
    }
}

/// A search query's words, and where they are in some text.
struct PCodeSearchTerms: Equatable, Sendable {
    let words: [String]

    static let markColor = NSColor.systemYellow.withAlphaComponent(0.34)

    /// Words too common to be worth marking beside a real one.
    private static let filler: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "do", "for", "in", "is", "it", "of", "on", "or",
        "that", "the", "this", "to", "was", "we", "with",
    ]

    init(query: String) {
        var seen: Set<String> = []
        let all = query.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let telling = all.filter { $0.count > 1 && !Self.filler.contains($0.lowercased()) }
        words = telling.isEmpty ? all : telling
    }

    /// How many different words `text` holds.
    func count(in text: String) -> Int {
        words.reduce(0) { $0 + (Self.ranges(of: $1, in: text as NSString).isEmpty ? 0 : 1) }
    }

    /// Every place a word is in `text`, in order and never overlapping (UTF-16).
    func ranges(in text: String) -> [NSRange] {
        let text = text as NSString
        var result: [NSRange] = []
        for range in words.flatMap({ Self.ranges(of: $0, in: text) }).sorted(by: { $0.location < $1.location }) {
            if let last = result.last, range.location < NSMaxRange(last) {
                result[result.count - 1] = last.union(range)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// Where a word starts with `word`, as the index matches; failing that, anywhere inside
    /// one, as titles match; failing that, its parts (the index splits `app-lock` in two).
    private static func ranges(of word: String, in text: NSString) -> [NSRange] {
        let anywhere = occurrences(of: word, in: text)
        if !anywhere.isEmpty {
            let starts = anywhere.filter { range in
                range.location == 0 || !isWordCharacter(text.character(at: range.location - 1))
            }
            return starts.isEmpty ? anywhere : starts
        }
        let parts = word.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 1 }
        return parts.count > 1 ? parts.flatMap { ranges(of: $0, in: text) } : []
    }

    private static func occurrences(of word: String, in text: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var from = 0
        while from < text.length {
            let found = text.range(
                of: word, options: [.caseInsensitive, .diacriticInsensitive],
                range: NSRange(location: from, length: text.length - from))
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            from = NSMaxRange(found)
        }
        return result
    }

    private static func isWordCharacter(_ unit: unichar) -> Bool {
        // A surrogate half is never a letter worth joining here.
        Unicode.Scalar(unit).map(CharacterSet.alphanumerics.contains) ?? false
    }
}
