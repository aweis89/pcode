import Foundation

/// How much of a still-arriving Markdown block can be shown before it settles.
///
/// Waiting for the whole block leaves the reader looking at nothing while a long paragraph
/// or list is written. A paragraph or list only ever grows at its end, so everything up to
/// the last word with no inline markup still open already looks the way it will when
/// finished. Anything less certain (tables, fences, quotes, headings, link definitions, an
/// unclosed `**` or link) waits for `MarkdownSettler`, as it always has.
///
/// A top-level code fence is certain a line at a time: see `codeChunks`.
enum MarkdownDraft {
    /// The stable start of `tail` (the settler's unsettled source), or `nil` when none of it
    /// can be shown yet.
    static func stablePrefix(of tail: String) -> String? {
        // A definition changes how text before it reads.
        guard !tail.contains("]:") else { return nil }
        let source = Array(tail.unicodeScalars)
        var lineStart = 0
        var start: Int?
        var list: (marker: Unicode.Scalar, contentIndent: Int)?
        var afterBlank = false
        var inline = InlineScanner()
        var cut: Int?

        scan: while lineStart < source.count {
            let end = source[lineStart...].firstIndex(of: "\n") ?? source.count
            let isComplete = end < source.count
            defer { lineStart = end + 1 }

            var content = lineStart
            while content < end, isSpace(source[content]) { content += 1 }
            guard content < end else {
                guard isComplete else { break }
                if start == nil { continue }
                // Past a paragraph is the next block's business; a list runs on.
                guard list != nil else { break }
                inline = InlineScanner()
                afterBlank = true
                continue
            }
            let indent = content - lineStart
            let line = source[content..<end]
            guard !startsOtherBlock(line) else { break }
            // In a paragraph, an image on a line of its own settles as a row of its own.
            guard list != nil || line.first != "!" || (line.count > 1 && line.dropFirst().first != "[")
            else { break }

            if let marker = listMarker(line) {
                let contentIndent = marker.contentStart - lineStart
                if start == nil {
                    guard indent <= 3 else { break }
                    list = (marker.kind, contentIndent)
                } else {
                    // A list after a paragraph, or one with another marker, is a new block.
                    guard let list, indent >= list.contentIndent || marker.kind == list.marker else { break }
                }
                inline = InlineScanner()
                content = marker.contentStart
                // What follows a marker can itself open a list, a fence or a quote.
                while true {
                    guard !startsOtherBlock(source[content..<end]) else { break scan }
                    guard let nested = listMarker(source[content..<end]) else { break }
                    content = nested.contentStart
                }
            } else {
                // "2" or "12." may be about to become a list marker.
                if !isComplete, line.allSatisfy({ isDigit($0) || $0 == "." || $0 == ")" }) { break }
                if start == nil {
                    guard indent <= 3 else { break }
                } else if afterBlank, let list {
                    guard (list.contentIndent...list.contentIndent + 3).contains(indent) else { break }
                }
            }
            if start == nil { start = lineStart }
            afterBlank = false
            if let found = inline.scan(source, from: content, to: end, isComplete: isComplete) { cut = found }
        }

        guard let start, let cut, cut > start else { return nil }
        return String(String.UnicodeScalarView(source[start..<cut]))
    }

    /// `stablePrefix` once text has stopped arriving: the last word counts as whole, unless it
    /// ends in a character that could still turn out to be markup.
    static func pausedPrefix(of tail: String) -> String? {
        let lastLine = tail.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        guard let last = lastLine.last, !"_~[]<>\\|-+=#&".contains(last),
              // "2" or "12." may be about to become a list marker.
              !lastLine.allSatisfy({ $0.isWhitespace || $0.isNumber || $0 == "." || $0 == ")" }),
              // Stars after a space are about to open something.
              last != "*" || lastLine.last(where: { $0 != "*" })?.isWhitespace == false
        else { return stablePrefix(of: tail) }
        return stablePrefix(of: tail + " ")
    }

    /// The complete lines of the code fence `tail` starts with, in the chunks they settle as, or
    /// `nil` if it doesn't start with one or it has no code yet. A figure waits until it is whole; one
    /// that takes long to write (`Drawing`) has a row that says so.
    static func codeChunks(of tail: String) -> [MarkdownBlock]? {
        guard let first = tail.first(where: { !$0.isWhitespace }), first == "`" || first == "~",
              let end = tail.utf8.lastIndex(of: UInt8(ascii: "\n"))
        else { return nil }
        let chunks = TranscriptMarkdown.parseBlocks(String(tail[...end]), recoverDrawing: false).prefix { block in
            if case .codeBlock = block { return true }
            return false
        }
        guard case .codeBlock(let language, _, let fullCode, _, let count, let indent) = chunks.first,
              !fullCode.isEmpty else { return nil }
        if Drawing.isNamed(by: language ?? "") || language == Drawing.unfinishedMermaid, indent.quoteDepth == 0 {
            return [.codeBlock(
                language: TranscriptFigure.pendingLanguage, code: " ", fullCode: " ", chunkIndex: 0, totalChunks: 1,
                indent: indent)]
        }
        guard !TranscriptFigure.isNamed(by: language ?? "") else { return nil }
        // Past the closing fence is the next block's business.
        return Array(chunks.prefix(count))
    }

    /// How many of `blocks`, from the first, are prose that `draft` already showed in full.
    static func countShown(of blocks: [MarkdownBlock], draft: String?) -> Int {
        guard let draft else { return 0 }
        // Rows split out of a list lose its indentation, so only the characters count.
        var rest = draft.filter { !$0.isWhitespace }[...]
        var count = 0
        for block in blocks {
            guard case .prose(let markdown, _, _, _) = block else { break }
            let text = markdown.filter { !$0.isWhitespace }
            guard !text.isEmpty, rest.hasPrefix(text) else { break }
            rest = rest.dropFirst(text.count)
            count += 1
        }
        return count
    }

    /// Whether a line starts a block that isn't drafted, or could turn out to.
    private static func startsOtherBlock(_ line: ArraySlice<Unicode.Scalar>) -> Bool {
        guard let first = line.first else { return false }
        switch first {
        case "#", ">", "|", "<":
            return true
        case "`", "~":
            return line.prefix(3).allSatisfy { $0 == first }
        case "-", "=", "*", "_", "+":
            // A thematic break, a setext underline, or the first character of any of them.
            return line.allSatisfy { $0 == first || isSpace($0) }
        default:
            return false
        }
    }

    /// The list marker opening `line` and where its text starts, once there is text.
    private static func listMarker(
        _ line: ArraySlice<Unicode.Scalar>
    ) -> (kind: Unicode.Scalar, contentStart: Int)? {
        var index = line.startIndex
        while index < line.endIndex, isDigit(line[index]) { index += 1 }
        let digits = index - line.startIndex
        guard index < line.endIndex, digits <= 9 else { return nil }
        let kind = line[index]
        guard digits > 0 ? (kind == "." || kind == ")") : (kind == "-" || kind == "*" || kind == "+") else { return nil }
        index += 1
        guard index < line.endIndex, isSpace(line[index]) else { return nil }
        while index < line.endIndex, isSpace(line[index]) { index += 1 }
        // A task's checkbox belongs to its marker: alone it would show as "[ ]".
        if line.endIndex - index >= 4, line[index] == "[", line[index + 2] == "]", isSpace(line[index + 3]) {
            index += 4
        }
        return (kind, index)
    }

    static func isSpace(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "\t" || scalar == "\r" }
    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    /// Tracks inline markup still open. It errs towards "open", which only means waiting.
    private struct InlineScanner {
        private var codeFence = 0
        private var stars = 0
        private var underscores = 0
        private var strikes = 0
        private var brackets = 0
        private var destination = 0
        private var inAngle = false

        private var isBalanced: Bool {
            codeFence == 0 && stars == 0 && underscores == 0 && strikes == 0
                && brackets == 0 && destination == 0 && !inAngle
        }

        /// Read one line's text, returning the last place it can be cut.
        mutating func scan(_ s: [Unicode.Scalar], from: Int, to end: Int, isComplete: Bool) -> Int? {
            var cut: Int?
            var i = from
            while i < end {
                let c = s[i]
                var run = 1
                if c == "`" || c == "*" || c == "_" || c == "~" {
                    while i + run < end, s[i + run] == c { run += 1 }
                }
                let before = i > from ? s[i - 1] : " "
                let after = i + run < end ? s[i + run] : " "

                if codeFence > 0 {
                    if c == "`", run == codeFence { codeFence = 0 }
                } else if inAngle {
                    if c == ">" { inAngle = false }
                } else if c == "\\" {
                    run = 2
                } else if destination > 0 {
                    if c == "(" { destination += 1 } else if c == ")" { destination -= 1 }
                } else {
                    switch c {
                    case "`":
                        codeFence = run
                    case "*":
                        Self.toggle(&stars, run, opens: !isSpace(after), closes: !isSpace(before))
                    case "_":
                        // Inside a word (`snake_case`) it is only an underscore.
                        Self.toggle(
                            &underscores, run,
                            opens: !isSpace(after) && !before.properties.isAlphabetic && !isDigit(before),
                            closes: !isSpace(before) && !after.properties.isAlphabetic && !isDigit(after))
                    case "~" where run >= 2 || strikes > 0 || after.properties.isAlphabetic:
                        // Not `~200` or `~/path`, which are far likelier than a struck number.
                        Self.toggle(&strikes, run, opens: !isSpace(after), closes: !isSpace(before))
                    case "[":
                        brackets += 1
                    case "]" where brackets > 0:
                        brackets -= 1
                        if after == "(" {
                            destination = 1
                            run = 2
                        }
                    case "<" where after == "/" || after == "!" || after.properties.isAlphabetic:
                        inAngle = true
                    default:
                        // Scripts written without spaces can break before any character.
                        let endsWord = isSpace(c) && !isSpace(before)
                        if i > from, isBalanced, endsWord || Self.isUnspacedScript(c) { cut = i }
                    }
                }
                i += run
            }
            if isComplete, isBalanced {
                var textEnd = end
                while textEnd > from, isSpace(s[textEnd - 1]) { textEnd -= 1 }
                // A trailing backslash is a line break, but only once another line follows.
                if textEnd > from, s[textEnd - 1] != "\\" { cut = textEnd }
            }
            return cut
        }

        private static func toggle(_ open: inout Int, _ run: Int, opens: Bool, closes: Bool) {
            var left = run
            if closes {
                let closed = min(left, open)
                open -= closed
                left -= closed
            }
            if opens { open += left }
        }

        private static func isUnspacedScript(_ c: Unicode.Scalar) -> Bool {
            // Kana and CJK ideographs, leaving out the closing punctuation before them.
            (0x3040...0x30FF).contains(c.value) || (0x3400...0x9FFF).contains(c.value)
        }
    }
}
