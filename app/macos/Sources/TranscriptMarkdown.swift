import AppKit
import Foundation
import Markdown

/// One cell inside a GFM table, holding both raw inline Markdown and plain text.
struct MarkdownTableCell: Equatable {
    let markdown: String
    let plainText: String
}

/// Structured GFM table extracted from Markdown AST.
struct MarkdownTable: Equatable {
    enum Alignment: Equatable {
        /// No alignment given in the Markdown: left, or right for a column of numbers.
        case natural
        case left
        case center
        case right
    }

    let headers: [MarkdownTableCell]
    let alignments: [Alignment]
    let rows: [[MarkdownTableCell]]

    /// Plain-text tab-separated representation (without raw Markdown syntax) for cross-item copy.
    var plainText: String {
        var lines: [String] = []
        lines.reserveCapacity(rows.count + 1)
        if !headers.isEmpty {
            lines.append(headers.map(\.plainText).joined(separator: "\t"))
        }
        for row in rows {
            lines.append(row.map(\.plainText).joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }
}

/// List/blockquote nesting of a block split out of its container (fenced code inside a list
/// item or quote), so the pieces render at the inset they would have had inside it.
struct MarkdownIndent: Equatable {
    /// One entry per enclosing list item, outermost first: that item's list's largest ordered
    /// number (which sets its marker column width), or `nil` for a bullet list.
    var listMaxIndices: [Int?] = []
    /// Enclosing blockquotes.
    var quoteDepth = 0
    /// The callout the outermost quote is, if it is one.
    var callout: MarkdownCallout?
    /// For a slice of a split ordered list (its items, or one item's leading prose): the whole
    /// original list's largest number, so every slice uses the same marker column. Both are
    /// rounded up to the widest number of the same digit count (see `NestedCodeSplitter`).
    var slicedListMaxIndex: Int?

    static let none = MarkdownIndent()

    /// Enclosing list items (each adds one list content column).
    var listDepth: Int { listMaxIndices.count }

    // Mirrors `ProseAttributedRenderer.paragraphStyle` so split code cards line up with the
    // text column of the list item (or quote) they came from.
    static let quoteStep: CGFloat = 14
    static let quotePadding: CGFloat = 4
    static let listStep: CGFloat = 18
    static let listMarkerWidth: CGFloat = 20
    /// Gap between an ordered-list number's right edge and the item text.
    static let listMarkerGap: CGFloat = 6

    /// Font for list markers: body prose with tabular digits so `9.` and `10.` line up.
    static func markerFont(typography: TypographySnapshot, scale: CGFloat) -> NSFont {
        TypographySnapshot.monospacedDigits(
            typography.proseNSFont(scale: scale, weight: typography.weight.nsFontWeight))
    }

    /// Marker column width of a list: the default, widened for an ordered list to fit its
    /// largest number plus `listMarkerGap`.
    static func markerWidth(maxIndex: Int?, font: NSFont) -> CGFloat {
        guard let maxIndex else { return listMarkerWidth }
        let numberWidth = ("\(maxIndex)." as NSString).size(withAttributes: [.font: font]).width
        return max(listMarkerWidth, ceil(numberWidth + listMarkerGap))
    }

    /// Leading inset of the container's content column, in points.
    func leadingInset(typography: TypographySnapshot, scale: CGFloat = 1) -> CGFloat {
        var inset: CGFloat = 0
        if quoteDepth > 0 {
            inset += CGFloat(quoteDepth) * Self.quoteStep + Self.quotePadding
        }
        guard !listMaxIndices.isEmpty else { return inset }
        let font = Self.markerFont(typography: typography, scale: scale)
        let widths = listMaxIndices.map { Self.markerWidth(maxIndex: $0, font: font) }
        // Same steps as `paragraphStyle`: each enclosing list adds its marker column less the
        // default overlap, and the innermost adds its whole marker column.
        let overlap = Self.listMarkerWidth - Self.listStep
        return inset + widths.dropLast().reduce(0) { $0 + $1 - overlap } + (widths.last ?? 0)
    }
}

/// One copyable sub-section extracted from an assistant Markdown message, in document order
/// (mirrors `pcode.copy_ui.Snippet`).
struct CopySnippet: Equatable {
    enum Kind: Equatable {
        case quote
        case code(language: String?)
    }

    let kind: Kind
    let text: String
}

/// Top-level block split from a single Markdown message for virtualized rendering.
enum MarkdownBlock: Equatable {
    /// One or more contiguous prose elements (paragraphs, headings, lists, blockquotes, rules)
    /// rendered together in a single TextKit 2 block view so selection flows naturally across them.
    /// `indent` is non-zero for a slice of a list/quote that was split around fenced code.
    /// `quoteCopyText` is non-nil for the entry row of a copyable top-level blockquote (including
    /// one nested inside a list item), holding the unquoted, soft-unwrapped text matching `/copy`.
    case prose(
        markdown: String,
        referenceDefinitions: String = "",
        indent: MarkdownIndent = .none,
        quoteCopyText: String? = nil)
    /// Fenced or indented code block (chunked to <= `maxCodeLinesPerItem` lines). `indent` is
    /// non-zero for fenced code that sat inside a list item or blockquote.
    case codeBlock(
        language: String?,
        code: String,
        fullCode: String,
        chunkIndex: Int,
        totalChunks: Int,
        indent: MarkdownIndent = .none)
    /// GitHub Flavored Markdown table.
    case table(MarkdownTable)
}

/// Markdown parser and TextKit 2 `NSAttributedString` builder powered by `apple/swift-markdown`.
///
/// Security & layout invariants:
/// - Block directives are disabled (`options: []`).
/// - Raw HTML blocks and inline HTML are rendered as literal text.
/// - Only `http`, `https`, and local `file` URLs receive `.link` attributes.
/// - Fixed line heights keep mixed sans + mono inline code aligned on one baseline.
enum TranscriptMarkdown {
    static let maxCodeLinesPerItem = 200

    /// Returns `true` for link schemes permitted in rendered transcripts (`http`, `https`,
    /// and local `file` URLs without a remote host).
    static func isAllowedLinkURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "http" || scheme == "https" {
            return true
        }
        if scheme == "file" {
            return ExternalEditor.fileTarget(for: url, fileExists: { _ in true }) != nil
        }
        return false
    }

    /// Estimate only the rare rows with image syntax, using the same parser so code
    /// examples, remote links and incomplete streaming images don't reserve space.
    static func localImageCount(_ markdown: String, referenceDefinitions: String) -> Int {
        guard markdown.contains("![") else { return 0 }
        struct Counter: MarkupWalker {
            var count = 0
            mutating func visitImage(_ image: Image) {
                if MarkdownImage.localPath(image.source ?? "") != nil { count += 1 }
            }
        }
        var counter = Counter()
        counter.visit(Document(parsing: markdown + "\n\n" + referenceDefinitions))
        return counter.count
    }

    /// Split a Markdown string into top-level virtualized blocks.
    ///
    /// Each top-level prose element (paragraph, heading, list, blockquote, thematic break)
    /// becomes its own `.prose` block so settled streaming blocks are laid out once at final
    /// geometry and never re-laid-out when later paragraphs arrive.
    static func parseBlocks(_ markdown: String) -> [MarkdownBlock] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let document = Document(parsing: markdown, options: [])
        let lines = splitMarkdownLines(markdown)
        let refDefs = extractLinkReferenceDefinitions(from: lines, document: document)
        return blocks(for: document.children, lines: lines, referenceDefinitions: refDefs)
    }

    /// Parse complete lines once. Keep the *whole* last AST child open, not just its last
    /// rendered row: list numbering, quote copy text and all chunks of one code card can
    /// still change together. Return a byte boundary in the original, unnormalized source.
    static func settledPrefix(
        of source: String
    ) -> (blocks: [MarkdownBlock], bytes: Int, retainContext: Bool, openFence: String?) {
        let document = Document(parsing: source, options: [])
        let lines = splitMarkdownLines(source)
        let children = Array(document.children)
        guard let last = children.last else {
            // A definition alone may still acquire a title on the next line.
            return ([], source.utf8.contains(UInt8(ascii: "[")) ? 0 : source.utf8.count, false, nil)
        }

        // GFM can synthesize a range-less paragraph before a table whose source range
        // includes that paragraph. Its fallback formatting depends on the document prefix;
        // leave it for the authoritative parse instead of emitting it twice or differently.
        guard children.allSatisfy({ $0.range != nil }) else { return ([], 0, false, nil) }
        let blank = lines.count >= 3 && lines[lines.count - 2].isEmpty
        let closed: Bool
        var openFence: String?
        if let code = last as? CodeBlock {
            if NestedCodeSplitter.isUnclosedFence(code, lines: lines), let line = code.range?.lowerBound.line {
                let opening = lines[line - 1].drop { $0 == " " }
                openFence = String(opening.prefix { $0 == opening.first })
            }
            closed = blank && openFence == nil && NestedCodeSplitter.isFenced(code, lines: lines)
        } else {
            // Other nodes (even thematic breaks) can extend their source range across blanks.
            closed = blank && (last is Paragraph || last is Table || last is Heading)
        }

        var count = children.count
        var end = source.endIndex
        if !closed {
            count -= 1
            guard count > 0, let start = last.range?.lowerBound.line, lines.indices.contains(start - 1)
            else { return ([], 0, false, openFence) }
            end = lines[start - 1].startIndex
        }
        let defs = extractLinkReferenceDefinitions(from: lines, document: document)
        let settled = blocks(for: children.prefix(count), lines: lines, referenceDefinitions: defs)
        // Definitions have document-wide scope (including links inside table cells).
        // Keep this source window intact rather than dropping or reconstructing them.
        // cmark may include a definition in the source range of the following paragraph,
        // so the uncovered-line extraction above alone isn't sufficient to detect them.
        return (settled, source.utf8.distance(from: source.startIndex, to: end), source.contains("]:"), openFence)
    }

    private static func blocks(
        for children: some Sequence<any Markup>, lines: [Substring], referenceDefinitions refDefs: String
    ) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        blocks.reserveCapacity(8)

        for child in children {
            if let codeBlock = child as? CodeBlock {
                appendCodeBlock(codeBlock, indent: .none, to: &blocks)
            } else if let table = child as? Table {
                blocks.append(.table(extractTable(table)))
            } else if let blockQuote = child as? BlockQuote {
                if NestedCodeSplitter.containsFencedCode(blockQuote, lines: lines) {
                    var splitter = NestedCodeSplitter(lines: lines, referenceDefinitions: refDefs)
                    splitter.split(blockQuote)
                    blocks.append(contentsOf: splitter.blocks)
                } else {
                    let quoteCopy = quoteCopyText(for: blockQuote, in: lines)
                    let slice = sourceSlice(for: blockQuote, in: lines) ?? blockQuote.format()
                    if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        blocks.append(.prose(
                            markdown: slice,
                            referenceDefinitions: refDefs,
                            quoteCopyText: quoteCopy))
                    }
                }
            } else if child is ListItemContainer,
                      NestedCodeSplitter.needsSplit(child, lines: lines, inQuote: false)
            {
                var splitter = NestedCodeSplitter(lines: lines, referenceDefinitions: refDefs)
                splitter.split(child)
                blocks.append(contentsOf: splitter.blocks)
            } else if let paragraph = child as? Paragraph,
                      let pieces = MarkdownImage.pieces(
                          of: paragraph, lines: lines, referenceDefinitions: refDefs)
            {
                blocks += pieces.map { .prose(markdown: $0, referenceDefinitions: refDefs) }
            } else {
                let slice = sourceSlice(for: child, in: lines) ?? child.format()
                if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(.prose(markdown: slice, referenceDefinitions: refDefs))
                }
            }
        }
        return blocks
    }

    /// Whether `markdown` ends inside a fenced code block nested in a list item or blockquote
    /// that has not been closed yet. (`StreamingMessageDiffer.detectTrailingOpenFence`
    /// only sees fences at column 0.) While it is open, later text still grows the block, so
    /// none of its chunks may settle.
    static func endsInOpenNestedFence(_ markdown: String) -> Bool {
        let document = Document(parsing: markdown, options: [])
        let lines = splitMarkdownLines(markdown)
        var node: any Markup = document
        while let last = Array(node.children).last,
              last is ListItemContainer || last is ListItem || last is BlockQuote || last is CodeBlock
        {
            node = last
        }
        guard let code = node as? CodeBlock, code.parent is ListItem || code.parent is BlockQuote else {
            return false
        }
        return NestedCodeSplitter.isUnclosedFence(code, lines: lines)
    }

    /// Append `codeBlock` as one `.codeBlock` item per <= `maxCodeLinesPerItem`-line chunk.
    fileprivate static func appendCodeBlock(
        _ codeBlock: CodeBlock,
        indent: MarkdownIndent,
        to blocks: inout [MarkdownBlock]
    ) {
        let rawCode = codeBlock.code.hasSuffix("\n")
            ? String(codeBlock.code.dropLast())
            : codeBlock.code
        let lang = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLang = (lang?.isEmpty == false) ? lang : nil
        let chunks = chunkLines(rawCode, maxLines: maxCodeLinesPerItem)
        for (idx, chunk) in chunks.enumerated() {
            blocks.append(.codeBlock(
                language: normalizedLang,
                code: chunk,
                fullCode: rawCode,
                chunkIndex: idx,
                totalChunks: chunks.count,
                indent: indent))
        }
    }

    /// Render a prose Markdown slice into a rich `NSAttributedString` for `TextKit2BlockView`.
    /// `indent` starts rendering inside that many enclosing list items / blockquotes.
    static func attributedString(
        forProse markdown: String,
        referenceDefinitions: String = "",
        indent: MarkdownIndent = .none,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        scale: CGFloat = 1.0
    ) -> NSAttributedString {
        let parseInput = referenceDefinitions.isEmpty ? markdown : (markdown + "\n\n" + referenceDefinitions)
        let document = Document(parsing: parseInput, options: [])
        var renderer = ProseAttributedRenderer(typography: typography, theme: theme, baseScale: scale)
        renderer.enterContainers(indent)
        renderer.visit(document)
        let result = renderer.result
        while result.length > 0 && (result.string as NSString).character(at: result.length - 1) == 0x0A {
            result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
        }
        return result
    }

    /// Render an agent-authored prompt (`/btw` handoff or Conductor brief) as compact Markdown
    /// inside a single prompt row. Headings scale gently and single newlines stay visible so
    /// multi-line instructions keep their structure without competing with assistant replies.
    static func attributedString(
        forPromptMarkdown markdown: String,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight? = nil,
        inlineCodeFill: NSColor? = nil
    ) -> NSAttributedString {
        let document = Document(parsing: markdown, options: [])
        var renderer = ProseAttributedRenderer(
            typography: typography,
            theme: theme,
            baseScale: 1.0,
            baseWeightOverride: baseWeight,
            compactHeadings: true,
            preserveSoftBreaks: true,
            inlineCodeFillOverride: inlineCodeFill)
        renderer.visit(document)
        let result = renderer.result
        while result.length > 0 && (result.string as NSString).character(at: result.length - 1) == 0x0A {
            result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
        }
        return result
    }

    /// Render a human-typed prompt literally, highlighting only balanced single-line
    /// inline `` `code` `` spans (1 or 2 backticks; triple-backtick fences stay literal).
    /// Path-like spans become clickable `PathLink` pills just like in prose.
    static func attributedString(
        forHumanPrompt text: String,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight? = nil,
        inlineCodeFill: NSColor? = nil
    ) -> NSAttributedString {
        if let parts = QuotedPrompt.parts(of: text) {
            return attributedString(
                forQuotedPrompt: parts, typography: typography, theme: theme,
                baseWeight: baseWeight, inlineCodeFill: inlineCodeFill)
        }
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight

        var proseFont = typography.proseNSFont(weight: baseWeight)
        if typography.style == .mono {
            proseFont = TypographySnapshot.withoutLigatures(proseFont)
        }
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: proseFont,
            .foregroundColor: theme.foreground,
            .paragraphStyle: paragraph,
        ]
        let codeFont = TypographySnapshot.withoutLigatures(
            typography.codeNSFont(scale: typography.inlineCodeScale, weight: baseWeight))
        let pillFill = inlineCodeFill ?? theme.inlineCodeFill
        let outset = TextLayoutFragment.inlineCodePillOutset

        let result = NSMutableAttributedString()
        // Walk explicit line slices delimited by any newline character (`\n`, `\r\n`, `\r`, etc.)
        // so Swift's CRLF grapheme cluster never bridges backticks across separate lines.
        var lineStart = text.startIndex
        while lineStart <= text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(where: \.isNewline) ?? text.endIndex
            let rawLine = text[lineStart..<lineEnd]
            let chars = Array(rawLine)
            let count = chars.count
            var i = 0
            var literalStart = 0

            func flushLiteral(upTo end: Int) {
                guard end > literalStart else { return }
                let segment = String(chars[literalStart..<end])
                result.append(NSAttributedString(string: segment, attributes: bodyAttrs))
            }

            while i < count {
                if chars[i] != "`" {
                    i += 1
                    continue
                }
                var runEnd = i
                while runEnd < count && chars[runEnd] == "`" {
                    runEnd += 1
                }
                let tickCount = runEnd - i
                if tickCount >= 3 {
                    i = runEnd
                    continue
                }
                // Find the next run of exactly `tickCount` backticks on this same line.
                var closeIdx: Int? = nil
                var scan = runEnd
                while scan < count {
                    if chars[scan] != "`" {
                        scan += 1
                        continue
                    }
                    var closeEnd = scan
                    while closeEnd < count && chars[closeEnd] == "`" {
                        closeEnd += 1
                    }
                    if closeEnd - scan == tickCount {
                        closeIdx = scan
                        break
                    }
                    scan = closeEnd
                }
                guard let close = closeIdx else {
                    i = runEnd
                    continue
                }
                var inner = String(chars[runEnd..<close])
                if inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    i = close + tickCount
                    continue
                }
                flushLiteral(upTo: i)
                if inner.count >= 2, inner.first == " ", inner.last == " ",
                   inner.contains(where: { $0 != " " })
                {
                    inner = String(inner.dropFirst().dropLast())
                }
                if result.length > 0 {
                    let before = (result.string as NSString).rangeOfComposedCharacterSequence(at: result.length - 1)
                    let prev = (result.string as NSString).character(at: before.location)
                    if ![0x0A, 0x0D, 0x09, 0x2028, 0x2029].contains(prev),
                       result.attribute(.pcodeInlineCodeFill, at: before.location, effectiveRange: nil) == nil
                    {
                        let kern = (result.attribute(.kern, at: before.location, effectiveRange: nil) as? CGFloat) ?? 0
                        result.addAttribute(.kern, value: kern + outset, range: before)
                    }
                }
                var codeAttrs: [NSAttributedString.Key: Any] = [
                    .font: codeFont,
                    .foregroundColor: theme.inlineCodeForeground,
                    .pcodeInlineCodeFill: pillFill,
                    .paragraphStyle: paragraph,
                ]
                if let marker = PathLink.markerURL(forPathText: inner) ?? TaskLink.markerURL(forText: inner) {
                    codeAttrs[.link] = marker
                }
                let codeStart = result.length
                result.append(NSAttributedString(string: inner, attributes: codeAttrs))
                if result.length > codeStart {
                    let last = (result.string as NSString).rangeOfComposedCharacterSequence(at: result.length - 1)
                    result.addAttribute(.kern, value: outset, range: last)
                }
                i = close + tickCount
                literalStart = i
            }
            flushLiteral(upTo: count)

            if lineEnd == text.endIndex {
                break
            }
            let nextStart = text.index(after: lineEnd)
            result.append(NSAttributedString(string: String(text[lineEnd..<nextStart]), attributes: bodyAttrs))
            lineStart = nextStart
        }
        return result
    }

    /// Render inline-only Markdown (used for table cells so `- foo`, `# title`, `---` never
    /// become block-level lists, headings, or rules inside a table cell).
    static func attributedString(
        forInlineCell markdown: String,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        scale: CGFloat = 0.92,
        weight: NSFont.Weight? = nil
    ) -> NSAttributedString {
        // Parse as a 1x1 GFM table cell so cmark-gfm parses strictly inline content.
        let escaped = markdown.replacingOccurrences(of: "|", with: "\\|")
        let synthetic = "| \(escaped) |\n| --- |"
        let doc = Document(parsing: synthetic, options: [])
        var renderer = ProseAttributedRenderer(
            typography: typography,
            theme: theme,
            baseScale: scale,
            baseWeightOverride: weight)
        if let table = doc.children.first(where: { $0 is Table }) as? Table,
           let firstCell = table.head.cells.first(where: { _ in true })
        {
            for child in firstCell.children {
                renderer.visit(child)
            }
        } else {
            renderer.appendLiteral(markdown)
        }
        return renderer.result
    }

    static func chunkLines(_ text: String, maxLines: Int) -> [String] {
        guard maxLines > 0 else { return [text] }
        let allLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard allLines.count > maxLines else { return [text] }
        var chunks: [String] = []
        var i = 0
        while i < allLines.count {
            let end = min(allLines.count, i + maxLines)
            chunks.append(allLines[i..<end].joined(separator: "\n"))
            i = end
        }
        return chunks
    }

    /// Extract link reference definitions (`[label]: url`) that cmark-gfm consumes during parsing
    /// (so they do not appear in `document.children`) and preserve them for sliced prose blocks.
    private static func extractLinkReferenceDefinitions(
        from lines: [Substring],
        document: Document
    ) -> String {
        var covered = IndexSet()
        for child in document.children {
            if let range = child.range {
                let start = max(0, range.lowerBound.line - 1)
                let end = min(lines.count - 1, range.upperBound.line - 1)
                if start <= end {
                    covered.insert(integersIn: start...end)
                }
            }
        }
        var defs: [String] = []
        for idx in lines.indices where !covered.contains(idx) {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), trimmed.contains("]:") {
                defs.append(String(lines[idx]))
            }
        }
        return defs.joined(separator: "\n")
    }

    private static func sourceSlice(for markup: any Markup, in lines: [Substring]) -> String? {
        guard let range = markup.range else { return nil }
        let startLine = range.lowerBound.line - 1
        let endLine = range.upperBound.line - 1
        guard startLine >= 0, endLine >= startLine, endLine < lines.count else { return nil }
        return lines[startLine...endLine].joined(separator: "\n")
    }

    /// Split `text` strictly on CommonMark line endings (`\r\n`, `\r`, `\n`), preserving
    /// U+2028/form feeds so line indices stay aligned with `swift-markdown` AST ranges.
    static func splitMarkdownLines(_ text: String) -> [Substring] {
        var result: [Substring] = []
        let scalars = text.unicodeScalars
        var lineStart = scalars.startIndex
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let scalar = scalars[idx]
            if scalar == "\n" {
                result.append(text[lineStart..<idx])
                idx = scalars.index(after: idx)
                lineStart = idx
            } else if scalar == "\r" {
                result.append(text[lineStart..<idx])
                let next = scalars.index(after: idx)
                if next < scalars.endIndex, scalars[next] == "\n" {
                    idx = scalars.index(after: next)
                } else {
                    idx = next
                }
                lineStart = idx
            } else {
                idx = scalars.index(after: idx)
            }
        }
        result.append(text[lineStart..<scalars.endIndex])
        return result
    }

    /// Strip one outer `>` quote marker (`^[ \t]*> ?`) from each line, or leading whitespace
    /// on lazy continuation lines, matching `pcode.copy_ui._unquote`.
    static func unquoteLines(_ lines: [Substring], stripLeadingPrefixBeforeQuote: Bool = false) -> String {
        guard !lines.isEmpty else { return "" }
        var normalized = lines
        if stripLeadingPrefixBeforeQuote,
           let quoteIdx = normalized[0].firstIndex(of: ">"),
           quoteIdx > normalized[0].startIndex
        {
            normalized[0] = normalized[0][quoteIdx...]
        }
        let stripped = normalized.map { line -> String in
            if let afterMarker = stripSingleQuoteMarker(from: line) {
                return String(afterMarker)
            }
            return String(dropLeadingSpacesAndTabs(from: line))
        }
        let joined = stripped.joined(separator: "\n")
        return trimSurroundingNewlines(joined)
    }

    /// Return `markdown` with each paragraph's soft line breaks joined by spaces, keeping
    /// hard breaks (`  ` or unescaped `\`), blank lines, tables, and code blocks intact
    /// (mirrors `pcode.copy_ui._unwrap`).
    static func unwrapMarkdown(_ markdown: String) -> String {
        let scalars = markdown.unicodeScalars
        var endScalar = scalars.endIndex
        while endScalar > scalars.startIndex {
            let prev = scalars.index(before: endScalar)
            let s = scalars[prev]
            if s == "\n" || s == "\r" {
                endScalar = prev
            } else {
                break
            }
        }
        let trimmedString = String(markdown[..<endScalar])
        let lines = splitMarkdownLines(trimmedString)
        guard !lines.isEmpty else { return "" }

        let document = Document(parsing: markdown, options: [])
        var walker = ParagraphRangeWalker()
        walker.visit(document)

        var out: [String] = []
        out.reserveCapacity(lines.count)
        var index = 0
        while index < lines.count {
            let span = walker.paragraphs[index] ?? (end: index + 1, quoteDepth: 0)
            let end = min(max(index + 1, span.end), lines.count)
            var line = String(lines[index])
            if index + 1 < end {
                for following in lines[(index + 1)..<end] {
                    if let strippedHardBreak = stripHardBreak(from: line) {
                        out.append(strippedHardBreak)
                        line = String(following)
                    } else {
                        let continuation = stripQuoteMarkers(from: following, maxCount: span.quoteDepth)
                        let cleanContinuation = dropLeadingSpacesAndTabs(from: continuation)
                        line = "\(trimTrailingSpacesAndTabs(line)) \(cleanContinuation)"
                    }
                }
            }
            out.append(line)
            index = end
        }
        return out.joined(separator: "\n")
    }

    /// Extract the stripped, soft-unwrapped text for a top-level blockquote (or `nil` if empty).
    fileprivate static func quoteCopyText(for blockQuote: BlockQuote, in lines: [Substring]) -> String? {
        guard let range = blockQuote.range else { return nil }
        let startLine = range.lowerBound.line - 1
        let endLine = range.upperBound.line - 1
        guard startLine >= 0, endLine >= startLine, endLine < lines.count else { return nil }
        let unquoted = MarkdownCallout.droppingMarker(
            from: unquoteLines(Array(lines[startLine...endLine]), stripLeadingPrefixBeforeQuote: true))
        guard !unquoted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let unwrapped = unwrapMarkdown(unquoted)
        return unwrapped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : unwrapped
    }

    /// Extract the soft-unwrapped whole response plus every top-level quote and fenced code
    /// block in document order (mirrors `pcode.copy_ui.snippets`).
    static func copyableSnippets(from markdown: String) -> (response: String, snippets: [CopySnippet]) {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ("", [])
        }
        let lines = splitMarkdownLines(markdown)
        let document = Document(parsing: markdown, options: [])
        var walker = CopySnippetWalker(lines: lines)
        walker.visit(document)
        return (unwrapMarkdown(markdown), walker.snippets)
    }

    private static func stripSingleQuoteMarker(from line: Substring) -> Substring? {
        var rest = dropLeadingSpacesAndTabs(from: line)
        guard rest.first == ">" else { return nil }
        rest = rest.dropFirst()
        if rest.first == " " {
            rest = rest.dropFirst()
        }
        return rest
    }

    private static func stripQuoteMarkers(from line: Substring, maxCount: Int) -> Substring {
        guard maxCount > 0 else { return line }
        var rest = line
        for _ in 0..<maxCount {
            guard let next = stripSingleQuoteMarker(from: rest) else { break }
            rest = next
        }
        return rest
    }

    private static func dropLeadingSpacesAndTabs(from s: Substring) -> Substring {
        var rest = s
        while let ch = rest.first, ch == " " || ch == "\t" {
            rest = rest.dropFirst()
        }
        return rest
    }

    private static func trimTrailingSpacesAndTabs(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            let ch = s[prev]
            if ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(s[..<end])
    }

    private static func trimSurroundingNewlines(_ s: String) -> String {
        var slice = s[...]
        while slice.first == "\n" { slice = slice.dropFirst() }
        while slice.last == "\n" { slice = slice.dropLast() }
        return String(slice)
    }

    /// If `line` ends with a CommonMark hard break (two trailing spaces or an unescaped `\`),
    /// return `line` without the break marker and trailing spaces; otherwise `nil`.
    private static func stripHardBreak(from line: String) -> String? {
        if line.hasSuffix("  ") {
            return trimTrailingSpacesAndTabs(String(line.dropLast(2)))
        }
        if line.hasSuffix("\\") {
            var backslashCount = 0
            var idx = line.endIndex
            while idx > line.startIndex {
                let prev = line.index(before: idx)
                if line[prev] == "\\" {
                    backslashCount += 1
                    idx = prev
                } else {
                    break
                }
            }
            if backslashCount % 2 == 1 {
                return trimTrailingSpacesAndTabs(String(line.dropLast()))
            }
        }
        return nil
    }

    private struct ParagraphRangeWalker: MarkupWalker {
        var blockquoteDepth = 0
        var paragraphs: [Int: (end: Int, quoteDepth: Int)] = [:]

        mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
            blockquoteDepth += 1
            descendInto(blockQuote)
            blockquoteDepth -= 1
        }

        mutating func visitParagraph(_ paragraph: Paragraph) {
            if let range = paragraph.range {
                let start = range.lowerBound.line - 1
                let end = range.upperBound.line
                if start >= 0, end > start {
                    paragraphs[start] = (end: end, quoteDepth: blockquoteDepth)
                }
            }
        }
    }

    private struct CopySnippetWalker: MarkupWalker {
        let lines: [Substring]
        var blockquoteDepth = 0
        var snippets: [CopySnippet] = []

        mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
            if blockquoteDepth == 0, let text = TranscriptMarkdown.quoteCopyText(for: blockQuote, in: lines) {
                snippets.append(CopySnippet(kind: .quote, text: text))
            }
            blockquoteDepth += 1
            descendInto(blockQuote)
            blockquoteDepth -= 1
        }

        mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
            guard blockquoteDepth == 0,
                  NestedCodeSplitter.isFenced(codeBlock, lines: lines)
            else { return }
            let codeScalars = codeBlock.code.unicodeScalars
            var trimmedEnd = codeScalars.endIndex
            while trimmedEnd > codeScalars.startIndex {
                let prev = codeScalars.index(before: trimmedEnd)
                if codeScalars[prev] == "\n" {
                    trimmedEnd = prev
                } else {
                    break
                }
            }
            let trimmed = String(codeBlock.code[..<trimmedEnd])
            guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let rawLang = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lang = rawLang.split(whereSeparator: \.isWhitespace).first.map(String.init)
            snippets.append(CopySnippet(kind: .code(language: lang), text: trimmed))
        }
    }

    private static func extractTable(_ table: Table) -> MarkdownTable {
        let alignments: [MarkdownTable.Alignment] = table.columnAlignments.map { align in
            switch align {
            case .center: return .center
            case .right: return .right
            case .left: return .left
            case .none: return .natural
            }
        }
        let headers = Array(table.head.cells).map(extractCell)
        let rows = Array(table.body.rows).map { row in
            Array(row.cells).map(extractCell)
        }
        return MarkdownTable(headers: headers, alignments: alignments, rows: rows)
    }

    /// Grid cells don't host preview buttons. Keep the path in both the visible cell
    /// and the table's copy/selection text instead of silently dropping it.
    private struct TableImagePaths: MarkupRewriter {
        mutating func visitImage(_ image: Image) -> (any Markup)? {
            guard let path = MarkdownImage.localPath(image.source ?? "") else { return image }
            return InlineCode(image.plainText.isEmpty ? path : "\(image.plainText): \(path)")
        }
    }

    private static func extractCell(_ cell: Table.Cell) -> MarkdownTableCell {
        var md = cell.children.map { $0.format() }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        var plain = cell.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        if md.contains("![") {
            var paths = TableImagePaths()
            if let rewritten = paths.visit(cell) as? Table.Cell {
                md = rewritten.children.map { $0.format() }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                plain = rewritten.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return MarkdownTableCell(markdown: md, plainText: plain)
    }
}

/// Splits a top-level list or blockquote around the fenced code nested inside it, so each fence
/// becomes its own `.codeBlock` card and the prose around it stays `.prose`.
///
/// Prose pieces are re-sliced from source lines with the enclosing containers' prefixes
/// (`> `, list content indentation) stripped; the nesting travels in `MarkdownIndent`
/// instead, so each slice parses as a top-level list or paragraph that the renderer starts at
/// the right depth. List items keep their own markers, so ordered numbering continues (cmark
/// takes a list's start number from its first item).
private struct NestedCodeSplitter {
    /// One enclosing container's line prefix.
    enum Strip {
        case quote
        case listItem(markerLine: Int, width: Int)
    }

    /// Consecutive sibling blocks waiting to be emitted as one prose slice.
    private struct Run {
        let startLine: Int
        var endLine: Int
        let strips: [Strip]
        let indent: MarkdownIndent
    }

    let lines: [Substring]
    let referenceDefinitions: String
    private(set) var blocks: [MarkdownBlock] = []
    private var run: Run?

    init(lines: [Substring], referenceDefinitions: String) {
        self.lines = lines
        self.referenceDefinitions = referenceDefinitions
    }

    static func containsFencedCode(_ markup: any Markup, lines: [Substring]) -> Bool {
        if let code = markup as? CodeBlock {
            return isFenced(code, lines: lines)
        }
        return markup.children.contains { containsFencedCode($0, lines: lines) }
    }

    static func containsBlockQuote(_ markup: any Markup) -> Bool {
        if markup is BlockQuote { return true }
        return markup.children.contains { containsBlockQuote($0) }
    }

    /// Whether a container must be split: any fenced code, or (outside an existing quote)
    /// a list containing a top-level blockquote so that quote gets its own copy button.
    static func needsSplit(_ markup: any Markup, lines: [Substring], inQuote: Bool) -> Bool {
        if containsFencedCode(markup, lines: lines) { return true }
        if !inQuote, containsBlockQuote(markup) { return true }
        return false
    }

    /// Only fences become cards; indented code keeps the inline prose fallback.
    /// Verifies a real CommonMark opening fence (`>= 3` repeated `` ` `` or `~`, with no backtick
    /// in a backtick fence's info string, and not part of an indented code block's body).
    static func isFenced(_ code: CodeBlock, lines: [Substring]) -> Bool {
        guard let range = code.range else { return false }
        let lineIndex = range.lowerBound.line - 1
        guard lines.indices.contains(lineIndex) else { return false }
        let utf8 = lines[lineIndex].utf8
        let column = range.lowerBound.column - 1
        guard column >= 0, column <= utf8.count else { return false }
        let afterColumn = utf8.dropFirst(column)
        let leadingSpaces = afterColumn.prefix { $0 == UInt8(ascii: " ") }.count
        guard leadingSpaces <= 3 else { return false }
        let rest = afterColumn.dropFirst(leadingSpaces)
        guard let fenceByte = rest.first,
              fenceByte == UInt8(ascii: "`") || fenceByte == UInt8(ascii: "~")
        else { return false }
        let fenceLen = rest.prefix { $0 == fenceByte }.count
        guard fenceLen >= 3 else { return false }
        let info = rest.dropFirst(fenceLen)
        if fenceByte == UInt8(ascii: "`"), info.contains(UInt8(ascii: "`")) {
            return false
        }
        // An indented code block's first source line is part of `code.code`, whereas a fenced
        // block's opening fence line is never included in `code.code`. If the opening line's
        // text matches the start of `code.code` and its opening column was indented >= 4 spaces
        // after any container markers, it is an indented code block whose body happens to start
        // with ` ``` ` or `~~~`.
        if code.language == nil {
            let trimmedSource = String(decoding: rest, as: UTF8.self)
            let firstCodeLine = TranscriptMarkdown.splitMarkdownLines(code.code).first.map(String.init) ?? ""
            if !trimmedSource.isEmpty, firstCodeLine == trimmedSource {
                let beforeColumn = utf8.prefix(column)
                let trailingSpacesBefore = beforeColumn.reversed().prefix { $0 == UInt8(ascii: " ") }.count
                if trailingSpacesBefore >= 4 || beforeColumn.contains(UInt8(ascii: "\t")) {
                    return false
                }
            }
        }
        return true
    }

    /// Whether a fenced `code` block has no closing fence yet (its last line isn't a run of at
    /// least as many of the opening fence characters, once container prefixes are dropped).
    static func isUnclosedFence(_ code: CodeBlock, lines: [Substring]) -> Bool {
        guard isFenced(code, lines: lines), let range = code.range else { return false }
        let startIndex = range.lowerBound.line - 1
        let endIndex = range.upperBound.line - 1
        guard lines.indices.contains(startIndex) else { return false }
        guard endIndex > startIndex, lines.indices.contains(endIndex) else { return true }
        let column = max(0, range.lowerBound.column - 1)
        let opening = String(decoding: lines[startIndex].utf8.dropFirst(column), as: UTF8.self)
            .drop { $0 == " " }
        guard let fenceChar = opening.first else { return true }
        let fenceLength = opening.prefix { $0 == fenceChar }.count
        let closing = lines[endIndex].drop { $0 == " " || $0 == "\t" || $0 == ">" }
        let run = closing.prefix { $0 == fenceChar }.count
        let closed = run >= fenceLength && closing.dropFirst(run).allSatisfy { $0 == " " || $0 == "\t" }
        return !closed
    }

    mutating func split(_ container: any Markup) {
        splitContainer(container, strips: [], indent: .none)
        flushRun()
    }

    private mutating func attachQuoteCopyText(_ quoteCopyText: String, startingAt startIdx: Int) {
        guard startIdx < blocks.count else { return }
        for idx in startIdx..<blocks.count {
            if case .prose(let markdown, let refDefs, let indent, nil) = blocks[idx] {
                blocks[idx] = .prose(
                    markdown: markdown,
                    referenceDefinitions: refDefs,
                    indent: indent,
                    quoteCopyText: quoteCopyText)
                return
            }
        }
    }

    private func isSplitPoint(_ markup: any Markup, inQuote: Bool) -> Bool {
        if let code = markup as? CodeBlock {
            return Self.isFenced(code, lines: lines)
        }
        if markup is BlockQuote {
            return !inQuote || Self.containsFencedCode(markup, lines: lines)
        }
        if markup is ListItemContainer {
            return Self.needsSplit(markup, lines: lines, inQuote: inQuote)
        }
        return false
    }

    private mutating func splitContainer(_ node: any Markup, strips: [Strip], indent: MarkdownIndent) {
        if let blockQuote = node as? BlockQuote {
            if indent.quoteDepth == 0, !Self.containsFencedCode(blockQuote, lines: lines) {
                emitWholeBlockQuote(blockQuote, strips: strips, indent: indent)
                return
            }
            let startIdx = blocks.count
            var inner = indent
            if inner.quoteDepth == 0 { inner.callout = MarkdownCallout(blockQuote) }
            inner.quoteDepth += 1
            inner.slicedListMaxIndex = nil
            walk(Array(blockQuote.children), strips: strips + [.quote], indent: inner)
            if indent.quoteDepth == 0,
               let quoteCopy = TranscriptMarkdown.quoteCopyText(for: blockQuote, in: lines)
            {
                attachQuoteCopyText(quoteCopy, startingAt: startIdx)
            }
        } else {
            // A list: items without split points stay together (markers intact) as one slice. Every
            // slice carries the whole list's largest number so marker columns match.
            let inQuote = indent.quoteDepth > 0
            var listIndent = indent
            if let ordered = node as? OrderedList {
                // Markers use tabular digits, so only the digit count sets the column width.
                // Rounding up to the widest number with as many digits (3 -> 9, 12 -> 99)
                // keeps already-settled slices unchanged while a streaming list grows,
                // except when it crosses into another digit count.
                let maxIndex = Int(ordered.startIndex) + max(0, ordered.childCount - 1)
                listIndent.slicedListMaxIndex = Int(String(repeating: "9", count: String(maxIndex).count))
            }
            for child in node.children {
                if let item = child as? ListItem, Self.needsSplit(item, lines: lines, inQuote: inQuote) {
                    flushRun()
                    splitItem(item, strips: strips, indent: listIndent)
                } else {
                    extendRun(with: child, strips: strips, indent: listIndent)
                }
            }
            flushRun()
        }
    }

    private mutating func emitWholeBlockQuote(_ blockQuote: BlockQuote, strips: [Strip], indent: MarkdownIndent) {
        guard let range = blockQuote.range else { return }
        let start = range.lowerBound.line - 1
        let end = min(range.upperBound.line - 1, lines.count - 1)
        guard start >= 0, start <= end else { return }
        var sliced = (start...end).map { lineIdx in
            Self.apply(strips, to: lines[lineIdx], lineIndex: lineIdx)
        }
        while let last = sliced.last, last.allSatisfy(\.isWhitespace) {
            sliced.removeLast()
        }
        guard !sliced.isEmpty else { return }
        let quoteCopy = TranscriptMarkdown.quoteCopyText(for: blockQuote, in: lines)
        blocks.append(.prose(
            markdown: sliced.joined(separator: "\n"),
            referenceDefinitions: referenceDefinitions,
            indent: indent,
            quoteCopyText: quoteCopy))
    }

    /// Walk a container's block children, emitting fenced code as cards and grouping the rest.
    private mutating func walk(_ children: [any Markup], strips: [Strip], indent: MarkdownIndent) {
        let inQuote = indent.quoteDepth > 0
        for child in children {
            if let code = child as? CodeBlock, Self.isFenced(code, lines: lines) {
                flushRun()
                TranscriptMarkdown.appendCodeBlock(code, indent: indent, to: &blocks)
            } else if isSplitPoint(child, inQuote: inQuote) {
                flushRun()
                splitContainer(child, strips: strips, indent: indent)
            } else {
                extendRun(with: child, strips: strips, indent: indent)
            }
        }
        flushRun()
    }

    private mutating func splitItem(_ item: ListItem, strips: [Strip], indent: MarkdownIndent) {
        guard let range = item.range else { return }
        let markerLineIndex = range.lowerBound.line - 1
        guard lines.indices.contains(markerLineIndex) else { return }
        let markerLine = Self.apply(strips, to: lines[markerLineIndex], lineIndex: markerLineIndex)
        let contentOffset = Self.listContentOffset(markerLine) ?? 2
        let inQuote = indent.quoteDepth > 0
        // `indent` is the item's list's slice context; inside the item, that list encloses.
        var inner = indent
        inner.listMaxIndices.append(indent.slicedListMaxIndex)
        inner.slicedListMaxIndex = nil

        var children = Array(item.children)
        if let first = children.first, !isSplitPoint(first, inQuote: inQuote) {
            // The item's leading prose keeps its marker: slice from the marker line with only the
            // outer prefixes stripped, so it parses as a one-item list with its own number.
            run = Run(startLine: markerLineIndex, endLine: markerLineIndex, strips: strips, indent: indent)
            while let next = children.first, !isSplitPoint(next, inQuote: inQuote) {
                extendRun(with: next, strips: strips, indent: indent)
                children.removeFirst()
            }
            flushRun()
        } else {
            // Code or quote straight after the marker (`1. ```sh` or `1. > quote`): show the marker on its own line.
            let marker = Self.takeColumns(contentOffset, from: markerLine)
                .trimmingCharacters(in: .whitespaces)
            blocks.append(.prose(markdown: marker, referenceDefinitions: "", indent: indent))
        }
        walk(children, strips: strips + [.listItem(markerLine: markerLineIndex, width: contentOffset)], indent: inner)
    }

    private mutating func extendRun(with markup: any Markup, strips: [Strip], indent: MarkdownIndent) {
        guard let range = markup.range else { return }
        let start = range.lowerBound.line - 1
        let end = range.upperBound.line - 1
        if var pending = run {
            pending.endLine = max(pending.endLine, end)
            run = pending
        } else {
            run = Run(startLine: start, endLine: end, strips: strips, indent: indent)
        }
    }

    private mutating func flushRun() {
        guard let pending = run else { return }
        run = nil
        let end = min(pending.endLine, lines.count - 1)
        guard pending.startLine >= 0, pending.startLine <= end else { return }
        var sliced = (pending.startLine...end).map { lineIdx in
            Self.apply(pending.strips, to: lines[lineIdx], lineIndex: lineIdx)
        }
        while let last = sliced.last, last.allSatisfy(\.isWhitespace) {
            sliced.removeLast()
        }
        guard !sliced.isEmpty else { return }
        blocks.append(.prose(
            markdown: sliced.joined(separator: "\n"),
            referenceDefinitions: referenceDefinitions,
            indent: pending.indent))
    }

    /// Strip the enclosing containers' prefixes from one source line. Lazy continuation lines
    /// without a `>` or with less indentation are stripped as far as they go.
    static func apply(_ strips: [Strip], to line: Substring, lineIndex: Int) -> Substring {
        var rest = expandingPrefixTabs(line)
        for strip in strips {
            switch strip {
            case .quote:
                var candidate = rest
                var spaces = 0
                while spaces < 3, candidate.first == " " {
                    candidate = candidate.dropFirst()
                    spaces += 1
                }
                if candidate.first == ">" {
                    candidate = candidate.dropFirst()
                    if candidate.first == " " {
                        candidate = candidate.dropFirst()
                    }
                    rest = candidate
                }
            case .listItem(let markerLine, let width):
                if lineIndex == markerLine {
                    rest = dropColumns(width, from: rest)
                } else {
                    var removed = 0
                    while removed < width, rest.first == " " {
                        rest = rest.dropFirst()
                        removed += 1
                    }
                }
            }
        }
        return rest
    }

    /// Drop `width` columns (counting tabs to 4-column stops) from a list marker line so a
    /// child opening on the marker line (`2. > quote`) begins at its own syntax.
    private static func dropColumns(_ width: Int, from line: Substring) -> Substring {
        let splitIdx = columnBoundaryIndex(width, in: line)
        return line[splitIdx...]
    }

    /// Take the leading `width` columns (counting tabs to 4-column stops) from a list marker line.
    private static func takeColumns(_ width: Int, from line: Substring) -> Substring {
        let splitIdx = columnBoundaryIndex(width, in: line)
        return line[..<splitIdx]
    }

    private static func columnBoundaryIndex(_ width: Int, in line: Substring) -> Substring.Index {
        var column = 0
        var idx = line.startIndex
        while idx < line.endIndex, column < width {
            if line[idx] == "\t" {
                column += 4 - column % 4
            } else {
                column += 1
            }
            idx = line.index(after: idx)
        }
        return idx
    }

    /// Expand tabs in a line's leading container prefix (spaces, tabs, `>`) to 4-column tab
    /// stops, as CommonMark does, so prefixes can be stripped by counting spaces.
    static func expandingPrefixTabs(_ line: Substring) -> Substring {
        let prefixEnd = line.firstIndex { $0 != " " && $0 != "\t" && $0 != ">" } ?? line.endIndex
        guard line[..<prefixEnd].contains("\t") else { return line }
        var expanded = ""
        var column = 0
        for ch in line[..<prefixEnd] {
            if ch == "\t" {
                let width = 4 - column % 4
                expanded += String(repeating: " ", count: width)
                column += width
            } else {
                expanded.append(ch)
                column += 1
            }
        }
        return Substring(expanded + line[prefixEnd...])
    }

    /// Column where a list item's content starts, from its marker line (CommonMark rules:
    /// marker plus 1-4 following spaces, or marker plus one when 5+ spaces or nothing follow).
    static func listContentOffset(_ line: Substring) -> Int? {
        let chars = Array(line)
        var i = 0
        while i < 3, i < chars.count, chars[i] == " " {
            i += 1
        }
        guard i < chars.count else { return nil }
        if chars[i] == "-" || chars[i] == "+" || chars[i] == "*" {
            i += 1
        } else {
            var digits = 0
            while i < chars.count, digits < 9, chars[i].isASCII, chars[i].isNumber {
                i += 1
                digits += 1
            }
            guard digits > 0, i < chars.count, chars[i] == "." || chars[i] == ")" else { return nil }
            i += 1
        }
        let markerEnd = i
        // Whitespace after the marker, in columns (a tab runs to the next 4-column stop).
        var column = markerEnd
        while i < chars.count, chars[i] == " " || chars[i] == "\t" {
            column += chars[i] == "\t" ? 4 - column % 4 : 1
            i += 1
        }
        let spaces = column - markerEnd
        if i == chars.count || spaces == 0 || spaces > 4 {
            return markerEnd + 1
        }
        return markerEnd + spaces
    }
}

/// AST walker converting `swift-markdown` prose nodes into a TextKit 2 `NSAttributedString`.
private struct ProseAttributedRenderer: MarkupWalker {
    /// H5/H6 stay at body size (weight and secondary colour set them apart) so they never
    /// read smaller than the text they introduce.
    static let headingScales: [CGFloat] = [1.42, 1.26, 1.14, 1.04, 1.0, 1.0]
    /// Compact heading scales for agent-authored prompts so brief section titles don't overpower
    /// assistant headings below them.
    static let compactHeadingScales: [CGFloat] = [1.12, 1.08, 1.04, 1.0, 1.0, 1.0]
    static let listMarkerGap = MarkdownIndent.listMarkerGap
    /// Space between columns of a table nested in a list or quote.
    static let nestedTableColumnGap: CGFloat = 18
    /// Nested tables wider than this fall back to `a  |  b` rows rather than tab-aligned
    /// columns, which would wrap unreadably in a narrow column.
    static let nestedTableMaxGridWidth: CGFloat = 520

    let typography: TypographySnapshot
    let theme: TranscriptTheme
    let baseScale: CGFloat
    let baseWeightOverride: NSFont.Weight?
    let compactHeadings: Bool
    let preserveSoftBreaks: Bool
    let inlineCodeFillOverride: NSColor?

    let result = NSMutableAttributedString()

    private var currentScale: CGFloat
    private var boldDepth = 0
    private var italicDepth = 0
    private var strikethroughDepth = 0
    private var blockquoteDepth = 0
    /// The callout being rendered, and whether its first paragraph is still to come.
    private var callout: MarkdownCallout?
    private var awaitsCalloutTitle = false
    private var linkDepth = 0
    private var activeLinkURL: URL?
    /// A `PathLink` marker for the text being appended: clickable, but drawn as plain
    /// text because it only becomes a link if the path exists when the pointer reaches it.
    private var pathLinkURL: URL?
    private var listStack: [ListState] = []
    private var pendingListPrefix: String?
    private var inHeading = false
    private var headingLevel = 0
    /// First-line offset for the list-item paragraph whose marker was just emitted.
    private var markerLeadOffset: CGFloat = 0
    /// Set by `enterContainers` for a slice of a split ordered list: its depth and the
    /// original list's largest number.
    private var slicedList: (depth: Int, maxIndex: Int)?

    private struct ListState {
        let ordered: Bool
        var nextIndex: Int
        /// Marker column width; ordered lists widen it to fit their largest number.
        var markerWidth: CGFloat = MarkdownIndent.listMarkerWidth
    }

    private static func headingSpacing(level: Int, fontSize: CGFloat) -> (before: CGFloat, after: CGFloat) {
        TranscriptMarkdown.headingSpacing(level: level, fontSize: fontSize)
    }

    /// Fixed heading line height: the tighter heading ratio, but never shorter than the
    /// prose or inline-code font's own ascent + descent (tall custom families) so glyphs
    /// don't collide. Still min == max, so mixed sans + mono runs share a baseline.
    private func headingLineHeight(scale: CGFloat) -> CGFloat {
        let prose = typography.proseNSFont(scale: scale, weight: typography.weight.nsEmphasisWeight)
        let code = typography.codeNSFont(scale: scale * typography.inlineCodeScale)
        let glyphHeight = max(prose.ascender - prose.descender, code.ascender - code.descender)
        return max(typography.lineHeight(scale: scale, ratio: TypographySnapshot.headingLineHeightRatio),
                   ceil(glyphHeight))
    }

    /// Font for list markers: body prose with tabular digits so `9.` and `10.` line up.
    private var markerFont: NSFont {
        MarkdownIndent.markerFont(typography: typography, scale: currentScale)
    }

    init(
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseScale: CGFloat = 1.0,
        baseWeightOverride: NSFont.Weight? = nil,
        compactHeadings: Bool = false,
        preserveSoftBreaks: Bool = false,
        inlineCodeFillOverride: NSColor? = nil
    ) {
        self.typography = typography
        self.theme = theme
        self.baseScale = baseScale
        self.baseWeightOverride = baseWeightOverride
        self.compactHeadings = compactHeadings
        self.preserveSoftBreaks = preserveSoftBreaks
        self.inlineCodeFillOverride = inlineCodeFillOverride
        self.currentScale = baseScale
    }

    mutating func appendLiteral(_ string: String) {
        appendInlineText(string)
    }

    /// Start inside `indent`'s enclosing list items and quotes (a slice split around nested
    /// fenced code), so paragraph indents, bullet glyphs and quote bars match the unsplit list.
    mutating func enterContainers(_ indent: MarkdownIndent) {
        blockquoteDepth += indent.quoteDepth
        callout = indent.callout
        awaitsCalloutTitle = callout != nil
        for maxIndex in indent.listMaxIndices {
            listStack.append(ListState(
                ordered: false,
                nextIndex: 1,
                markerWidth: MarkdownIndent.markerWidth(maxIndex: maxIndex, font: markerFont)))
        }
        slicedList = indent.slicedListMaxIndex.map { (depth: listStack.count, maxIndex: $0) }
    }

    private var effectiveWeight: NSFont.Weight {
        if boldDepth > 0 || inHeading {
            let emphasis = typography.weight.nsEmphasisWeight
            guard let base = baseWeightOverride, base >= emphasis else {
                return emphasis
            }
            if base < .bold { return .bold }
            if base < .heavy { return .heavy }
            return .black
        }
        return baseWeightOverride ?? typography.weight.nsFontWeight
    }

    private var effectiveForeground: NSColor {
        if activeLinkURL != nil {
            return theme.linkColor
        }
        // H5 and H6 are the quiet levels; H4 is no larger than a bold line, so it keeps the ink.
        if inHeading && headingLevel >= 5 {
            return theme.secondaryForeground
        }
        // A callout is the answer speaking, not someone quoted, so its own text keeps the ink.
        if blockquoteDepth > (callout == nil ? 0 : 1) {
            return inHeading || boldDepth > 0 ? theme.prose : theme.secondaryForeground
        }
        return inHeading || boldDepth > 0 ? theme.strong : theme.prose
    }

    private func paragraphStyle(
        scale: CGFloat,
        spacingBefore: CGFloat = 0,
        spacingAfter: CGFloat = 6,
        isListItem: Bool = false,
        lineHeight: CGFloat? = nil
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        // A fixed min == max line height keeps mixed sans + mono runs on one baseline.
        let lh = lineHeight ?? typography.lineHeight(scale: scale)
        style.minimumLineHeight = lh
        style.maximumLineHeight = lh
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        // No orphan avoidance (`.standard`) or hyphenation: as a streamed paragraph grows, it
        // pulls a word down to join a lone last one, then puts it back up a word later.
        style.lineBreakStrategy = []
        style.hyphenationFactor = 0

        var leftIndent: CGFloat = 0
        if blockquoteDepth > 0 {
            leftIndent += CGFloat(blockquoteDepth) * MarkdownIndent.quoteStep + MarkdownIndent.quotePadding
        }
        if let top = listStack.last {
            let markerWidth = top.markerWidth
            // Each enclosing list steps in by its marker column less the default overlap
            // (`listMarkerWidth - listStep`), i.e. `listStep` for default-width markers.
            let overlap = MarkdownIndent.listMarkerWidth - MarkdownIndent.listStep
            let baseIndent = leftIndent + listStack.dropLast().reduce(0) { $0 + $1.markerWidth - overlap }
            if isListItem {
                // Ordered markers are pushed right so their numbers right-align (`9.` / `10.`)
                // without adding characters (copied text stays `N.\ttext`).
                style.firstLineHeadIndent = baseIndent + markerLeadOffset
                style.headIndent = baseIndent + markerWidth
                style.tabStops = [NSTextTab(textAlignment: .left, location: baseIndent + markerWidth)]
            } else {
                style.firstLineHeadIndent = baseIndent + markerWidth
                style.headIndent = baseIndent + markerWidth
            }
        } else {
            style.firstLineHeadIndent = leftIndent
            style.headIndent = leftIndent
        }
        return style
    }

    private func ensureNewlineBeforeBlock() {
        if result.length > 0 && (result.string as NSString).character(at: result.length - 1) != 0x0A {
            result.append(NSAttributedString(string: "\n"))
        }
    }

    private func applyBlockAttributes(to range: NSRange, style: NSParagraphStyle) {
        guard range.length > 0 else { return }
        result.addAttribute(.paragraphStyle, value: style, range: range)
        if blockquoteDepth > 0 {
            result.addAttribute(.pcodeBlockquoteDepth, value: blockquoteDepth, range: range)
            if let callout {
                result.addAttribute(.pcodeCalloutColor, value: callout.color(in: theme), range: range)
            }
        }
    }

    private mutating func appendCalloutTitle(_ callout: MarkdownCallout) {
        let start = result.length
        let scale = currentScale * 0.92
        result.append(NSAttributedString(
            string: callout.title + "\n",
            attributes: [
                .font: typography.proseNSFont(scale: scale, weight: typography.weight.nsEmphasisWeight),
                .foregroundColor: callout.color(in: theme),
            ]))
        applyBlockAttributes(
            to: NSRange(location: start, length: result.length - start),
            style: paragraphStyle(scale: scale, spacingAfter: 2))
    }

    /// Leading offset that right-aligns an ordered marker `prefix` in the current list's
    /// marker column (0 for bullets and checkboxes).
    private func leadOffset(forMarker prefix: String) -> CGFloat {
        guard let top = listStack.last, top.ordered, prefix.last == "." else { return 0 }
        let width = (prefix as NSString).size(withAttributes: [.font: markerFont]).width
        return max(0, (top.markerWidth - Self.listMarkerGap - width).rounded(.down))
    }

    private mutating func consumePendingListPrefixIfPresent() -> Bool {
        guard let prefix = pendingListPrefix else { return false }
        pendingListPrefix = nil
        markerLeadOffset = leadOffset(forMarker: prefix)
        let markerAttrs: [NSAttributedString.Key: Any] = [
            .font: markerFont,
            .foregroundColor: theme.secondaryForeground,
        ]
        result.append(NSAttributedString(string: prefix + "\t", attributes: markerAttrs))
        return true
    }

    private mutating func flushPendingListPrefixAsStandaloneLine() {
        guard let leftover = pendingListPrefix else { return }
        pendingListPrefix = nil
        markerLeadOffset = leadOffset(forMarker: leftover)
        ensureNewlineBeforeBlock()
        let start = result.length
        result.append(NSAttributedString(
            string: leftover + "\n",
            attributes: [
                .font: markerFont,
                .foregroundColor: theme.secondaryForeground,
            ]))
        applyBlockAttributes(
            to: NSRange(location: start, length: result.length - start),
            style: paragraphStyle(scale: currentScale, spacingAfter: 2, isListItem: true))
    }

    mutating func visitHeading(_ heading: Heading) {
        ensureNewlineBeforeBlock()
        let level = min(max(heading.level, 1), 6)
        let savedScale = currentScale
        inHeading = true
        headingLevel = level
        let scales = compactHeadings ? Self.compactHeadingScales : Self.headingScales
        currentScale = scales[level - 1] * baseScale

        let start = result.length
        let hasPrefix = consumePendingListPrefixIfPresent()
        descendInto(heading)
        result.append(NSAttributedString(string: "\n"))
        let range = NSRange(location: start, length: result.length - start)
        // More space above than below so a heading binds to the section it introduces.
        let spacing = compactHeadings
            ? (before: CGFloat(8), after: CGFloat(3))
            : Self.headingSpacing(level: level, fontSize: CGFloat(typography.size) * baseScale)
        applyBlockAttributes(
            to: range,
            style: paragraphStyle(
                scale: currentScale,
                spacingBefore: start == 0 ? 0 : spacing.before,
                spacingAfter: spacing.after,
                isListItem: hasPrefix,
                lineHeight: headingLineHeight(scale: currentScale)))

        inHeading = false
        headingLevel = 0
        currentScale = savedScale
    }

    /// Space below a list item: enough that items of two lines or more read as separate, and
    /// the same for short ones, so a list never re-spaces as an item streams in.
    static let listItemSpacing: CGFloat = 6

    mutating func visitParagraph(_ paragraph: Paragraph) {
        ensureNewlineBeforeBlock()
        var children = Array(paragraph.children)
        if awaitsCalloutTitle, let callout {
            awaitsCalloutTitle = false
            if let marker = MarkdownCallout.marker(of: paragraph) {
                appendCalloutTitle(callout)
                children.removeFirst(marker.length)
                guard !children.isEmpty else { return }
            }
        }
        let start = result.length
        let hasPrefix = consumePendingListPrefixIfPresent()

        for child in children { visit(child) }
        result.append(NSAttributedString(string: "\n"))
        let range = NSRange(location: start, length: result.length - start)
        let spacingAfter: CGFloat = listStack.isEmpty
            ? TranscriptMarkdown.paragraphSpacing(fontSize: CGFloat(typography.size) * baseScale)
            : Self.listItemSpacing
        applyBlockAttributes(
            to: range,
            style: paragraphStyle(scale: currentScale, spacingBefore: 0, spacingAfter: spacingAfter, isListItem: hasPrefix))
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
        // Flush any outer list marker before entering a nested blockquote so it stays outside the quote bar.
        flushPendingListPrefixAsStandaloneLine()
        let isOutermost = blockquoteDepth == 0
        if isOutermost {
            callout = MarkdownCallout(blockQuote)
            awaitsCalloutTitle = callout != nil
        }
        blockquoteDepth += 1
        descendInto(blockQuote)
        blockquoteDepth -= 1
        if isOutermost { callout = nil }
    }

    mutating func visitUnorderedList(_ unorderedList: UnorderedList) {
        flushPendingListPrefixAsStandaloneLine()
        listStack.append(ListState(ordered: false, nextIndex: 1))
        descendInto(unorderedList)
        listStack.removeLast()
    }

    mutating func visitOrderedList(_ orderedList: OrderedList) {
        flushPendingListPrefixAsStandaloneLine()
        let start = Int(orderedList.startIndex)
        var maxIndex = start + max(0, orderedList.childCount - 1)
        if let slicedList, slicedList.depth == listStack.count {
            // A slice of a split list: size the column for the whole original list.
            maxIndex = max(maxIndex, slicedList.maxIndex)
        }
        let markerWidth = MarkdownIndent.markerWidth(maxIndex: maxIndex, font: markerFont)
        listStack.append(ListState(ordered: true, nextIndex: start, markerWidth: markerWidth))
        descendInto(orderedList)
        listStack.removeLast()
    }

    mutating func visitListItem(_ listItem: ListItem) {
        let depth = listStack.count
        let ordered = listStack.last?.ordered ?? false
        var prefix: String
        if let checkbox = listItem.checkbox {
            prefix = checkbox == .checked ? "☑" : "☐"
        } else if ordered {
            prefix = "\(listStack[listStack.count - 1].nextIndex)."
        } else {
            let bullets = ["•", "◦", "▪"]
            prefix = bullets[max(0, depth - 1) % bullets.count]
        }
        if ordered {
            listStack[listStack.count - 1].nextIndex += 1
        }
        pendingListPrefix = prefix
        descendInto(listItem)
        flushPendingListPrefixAsStandaloneLine()
    }

    /// Fallback for code that `parseBlocks` leaves inside a prose slice (indented code in a
    /// list or quote; nested fences become separate code cards). Rendered as one paragraph of
    /// monospaced lines on a padded block background drawn by `TextLayoutFragment`, so it
    /// is never dropped by `MarkupWalker`'s default traversal.
    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
        // The marker goes on its own line so the block background can span the content column.
        flushPendingListPrefixAsStandaloneLine()
        ensureNewlineBeforeBlock()
        let start = result.length
        let raw = codeBlock.code.hasSuffix("\n") ? String(codeBlock.code.dropLast()) : codeBlock.code
        let codeFont = typography.codeNSFont(scale: currentScale * typography.codeBlockScale)
        let display = raw.replacingOccurrences(of: "\n", with: "\u{2028}")
        let attrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: theme.foreground,
            .pcodeCodeBlockFill: theme.codeBackground,
        ]
        result.append(NSAttributedString(string: display + "\n", attributes: attrs))
        let range = NSRange(location: start, length: result.length - start)
        let base = paragraphStyle(
            scale: currentScale * typography.codeBlockScale,
            spacingBefore: TextLayoutFragment.codeBlockFillPadding.height + 4,
            spacingAfter: TextLayoutFragment.codeBlockFillPadding.height + 6)
        let padded = (base.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        let padX = TextLayoutFragment.codeBlockFillPadding.width
        padded.firstLineHeadIndent += padX
        padded.headIndent += padX
        padded.tailIndent = -padX
        padded.lineBreakMode = .byCharWrapping
        applyBlockAttributes(to: range, style: padded)
    }

    /// Render a table nested inside a list or blockquote (top-level tables get their own grid
    /// view) as tab-aligned columns sized from the measured cell text, with an emphasised
    /// header row and a hairline under it. Grids too wide to fit fall back to `a  |  b` rows.
    mutating func visitTable(_ table: Table) {
        ensureNewlineBeforeBlock()
        flushPendingListPrefixAsStandaloneLine()
        // Cell text never contains tabs or newlines, which would break the grid.
        let clean: (Table.Cell) -> String = {
            $0.plainText.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        let rows: [[String]] = [Array(table.head.cells).map(clean)]
            + Array(table.body.rows).map { Array($0.cells).map(clean) }
        let cellScale = currentScale * 0.92
        let fonts = [
            typography.weight.nsEmphasisWeight,
            typography.weight.nsFontWeight,
        ].map { TypographySnapshot.monospacedDigits(typography.proseNSFont(scale: cellScale, weight: $0)) }

        let columnCount = rows.map(\.count).max() ?? 0
        var widths = [CGFloat](repeating: 0, count: columnCount)
        for (idx, row) in rows.enumerated() {
            let font = fonts[idx == 0 ? 0 : 1]
            for (col, text) in row.enumerated() {
                widths[col] = max(widths[col], ceil((text as NSString).size(withAttributes: [.font: font]).width))
            }
        }
        let gap = Self.nestedTableColumnGap
        let gridWidth = widths.reduce(0, +) + gap * CGFloat(max(0, columnCount - 1))
        let useGrid = columnCount > 1 && gridWidth <= Self.nestedTableMaxGridWidth
        let alignments = table.columnAlignments

        for (idx, row) in rows.enumerated() {
            let start = result.length
            let isHeader = idx == 0
            var attrs: [NSAttributedString.Key: Any] = [
                .font: fonts[isHeader ? 0 : 1],
                .foregroundColor: isHeader ? theme.foreground : theme.secondaryForeground,
            ]
            if useGrid && isHeader && rows.count > 1 {
                attrs[.pcodeTableHeaderRule] = theme.foreground.withAlphaComponent(0.18)
                attrs[.pcodeTableWidth] = gridWidth
            }
            let text = useGrid ? row.joined(separator: "\t") : row.joined(separator: "  |  ")
            result.append(NSAttributedString(string: text + "\n", attributes: attrs))
            let base = paragraphStyle(scale: cellScale, spacingAfter: isHeader && useGrid ? 7 : 3)
            guard useGrid, let style = base.mutableCopy() as? NSMutableParagraphStyle else {
                applyBlockAttributes(to: NSRange(location: start, length: result.length - start), style: base)
                continue
            }
            // One stop per column after the first (which starts at the head indent); right and
            // centre aligned columns anchor at their column's right edge / middle.
            var tabs: [NSTextTab] = []
            var x = style.headIndent
            for col in 0..<columnCount {
                if col > 0 {
                    let alignment = col < alignments.count ? alignments[col] : nil
                    switch alignment {
                    case .right?: tabs.append(NSTextTab(textAlignment: .right, location: x + widths[col]))
                    case .center?: tabs.append(NSTextTab(textAlignment: .center, location: x + widths[col] / 2))
                    default: tabs.append(NSTextTab(textAlignment: .left, location: x))
                    }
                }
                x += widths[col] + gap
            }
            style.tabStops = tabs
            style.firstLineHeadIndent = style.headIndent
            applyBlockAttributes(to: NSRange(location: start, length: result.length - start), style: style)
        }
    }

    mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) {
        ensureNewlineBeforeBlock()
        flushPendingListPrefixAsStandaloneLine()
        let start = result.length
        let attrs: [NSAttributedString.Key: Any] = [
            .font: typography.proseNSFont(scale: 0.6),
            .foregroundColor: NSColor.clear,
            .pcodeThematicBreak: theme.foreground.withAlphaComponent(0.18),
        ]
        result.append(NSAttributedString(string: "\u{00A0}\n", attributes: attrs))
        let range = NSRange(location: start, length: result.length - start)
        applyBlockAttributes(
            to: range,
            style: paragraphStyle(scale: 0.6, spacingBefore: 6, spacingAfter: 6))
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) {
        // Security invariant: raw HTML is always rendered as literal text.
        ensureNewlineBeforeBlock()
        let start = result.length
        let hasPrefix = consumePendingListPrefixIfPresent()
        let literal = html.rawHTML.trimmingCharacters(in: .newlines)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: typography.codeNSFont(scale: currentScale * typography.inlineCodeScale),
            .foregroundColor: theme.secondaryForeground,
        ]
        result.append(NSAttributedString(string: literal + "\n", attributes: attrs))
        applyBlockAttributes(
            to: NSRange(location: start, length: result.length - start),
            style: paragraphStyle(scale: currentScale, spacingAfter: 6, isListItem: hasPrefix))
    }

    // MARK: - Inline Nodes

    mutating func visitText(_ text: Text) {
        let string = text.string
        guard linkDepth == 0, activeLinkURL == nil else {
            appendInlineText(string)
            return
        }
        guard string.contains("http://") || string.contains("https://") else {
            appendTextLinkingPaths(string)
            return
        }
        appendTextAutolinkingBareURLs(string)
    }

    /// Appends plain prose with path-shaped words (`src/app.py:42`) and task-ID-shaped words
    /// (`3552b884`) marked as path and task links, and other hash-shaped ones as commit links.
    /// Overlapping ranges are skipped, so the one that starts first wins, then the task.
    private mutating func appendTextLinkingPaths(_ string: String) {
        let ranges = (PathLink.pathRanges(in: string) + TaskLink.idRanges(in: string)
            + CommitLink.hashRanges(in: string))
            .sorted { $0.range.location < $1.range.location }
        guard !ranges.isEmpty else {
            appendInlineText(string)
            return
        }
        let ns = string as NSString
        var cursor = 0
        for (range, url) in ranges where range.location >= cursor {
            if range.location > cursor {
                appendInlineText(ns.substring(with: NSRange(location: cursor, length: range.location - cursor)))
            }
            pathLinkURL = url
            appendInlineText(ns.substring(with: range))
            pathLinkURL = nil
            cursor = NSMaxRange(range)
        }
        if cursor < ns.length {
            appendInlineText(ns.substring(from: cursor))
        }
    }

    /// Splits a plain text node around bare `http://` and `https://` URLs, attaching `.link`
    /// only to validated URL runs while keeping trailing sentence punctuation outside the link.
    private mutating func appendTextAutolinkingBareURLs(_ string: String) {
        let ns = string as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let matches = Self.bareURLRegex.matches(in: string, range: fullRange)
        guard !matches.isEmpty else {
            appendInlineText(string)
            return
        }
        var cursor = 0
        for match in matches {
            let matchRange = match.range
            guard matchRange.location >= cursor else { continue }
            // Require a non-alphanumeric boundary before `http(s)://` so identifiers like
            // `foohttp://bar` aren't split into links.
            if let swiftRange = Range(matchRange, in: string), swiftRange.lowerBound > string.startIndex {
                let prevChar = string[string.index(before: swiftRange.lowerBound)]
                if prevChar.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                    continue
                }
            }
            let rawCandidate = ns.substring(with: matchRange)
            let trimmedCandidate = Self.stripTrailingURLPunctuation(rawCandidate)
            guard let url = URL(string: trimmedCandidate),
                  let host = url.host, !host.isEmpty,
                  TranscriptMarkdown.isAllowedLinkURL(url)
            else {
                continue
            }
            if matchRange.location > cursor {
                appendTextLinkingPaths(ns.substring(with: NSRange(location: cursor, length: matchRange.location - cursor)))
            }
            activeLinkURL = url
            appendInlineText(trimmedCandidate)
            activeLinkURL = nil
            cursor = matchRange.location + (trimmedCandidate as NSString).length
        }
        if cursor < ns.length {
            appendTextLinkingPaths(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
        }
    }

    private static let bareURLRegex: NSRegularExpression = {
        // Matches http:// or https:// followed by non-whitespace, non-delimiter characters.
        try! NSRegularExpression(pattern: #"https?://[^\s<>"]+"#, options: [])
    }()

    /// Strips trailing sentence punctuation and unbalanced closing brackets from a bare URL.
    private static func stripTrailingURLPunctuation(_ raw: String) -> String {
        var result = raw
        while let last = result.last {
            switch last {
            case ".", ",", ";", ":", "!", "?", "'", "\"", "\u{201D}", "\u{2019}":
                result.removeLast()
            case ")":
                let opens = result.filter { $0 == "(" }.count
                let closes = result.filter { $0 == ")" }.count
                if closes > opens {
                    result.removeLast()
                } else {
                    return result
                }
            case "]":
                let opens = result.filter { $0 == "[" }.count
                let closes = result.filter { $0 == "]" }.count
                if closes > opens {
                    result.removeLast()
                } else {
                    return result
                }
            case "}":
                let opens = result.filter { $0 == "{" }.count
                let closes = result.filter { $0 == "}" }.count
                if closes > opens {
                    result.removeLast()
                } else {
                    return result
                }
            default:
                return result
            }
        }
        return result
    }

    mutating func visitSoftBreak(_ softBreak: SoftBreak) {
        appendInlineText(preserveSoftBreaks ? "\u{2028}" : " ")
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) {
        // Use Unicode Line Separator so hard line breaks stay in the same paragraph
        // (preserving hanging list indents and avoiding extra paragraphSpacing).
        appendInlineText("\u{2028}")
    }

    mutating func visitStrong(_ strong: Strong) {
        boldDepth += 1
        descendInto(strong)
        boldDepth -= 1
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) {
        italicDepth += 1
        descendInto(emphasis)
        italicDepth -= 1
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
        strikethroughDepth += 1
        descendInto(strikethrough)
        strikethroughDepth -= 1
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
        // Literal characters: a ligated `->` or `!=` would misstate what to type.
        let codeFont = TypographySnapshot.withoutLigatures(typography.codeNSFont(
            scale: currentScale * typography.inlineCodeScale,
            weight: effectiveWeight,
            italic: italicDepth > 0))
        let inlineCodeForeground: NSColor = {
            if activeLinkURL != nil { return theme.linkColor }
            if blockquoteDepth > 0 { return theme.secondaryForeground }
            return theme.inlineCodeForeground
        }()
        var attrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: inlineCodeForeground,
            .pcodeInlineCodeFill: inlineCodeFillOverride ?? theme.inlineCodeFill,
        ]
        if strikethroughDepth > 0 {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if let url = activeLinkURL {
            // Accent colour marks links; no permanent underline.
            attrs[.link] = url
        } else if linkDepth == 0,
                  let marker = PathLink.markerURL(forPathText: inlineCode.code)
                      ?? TaskLink.markerURL(forText: inlineCode.code)
                      ?? CommitLink.markerURL(forText: inlineCode.code)
        {
            attrs[.link] = marker
        }
        // The pill reaches `inlineCodePillOutset` past the glyphs on each side; open that
        // much room beside it so neighbouring words don't touch the fill. Kerning moves the
        // glyphs without adding characters, so copied text is unchanged.
        let outset = TextLayoutFragment.inlineCodePillOutset
        if result.length > 0 {
            // Whole composed character, so an emoji's surrogate pair isn't split.
            let before = (result.string as NSString).rangeOfComposedCharacterSequence(at: result.length - 1)
            let previous = (result.string as NSString).character(at: before.location)
            if ![0x0A, 0x09, 0x2028].contains(previous),
               result.attribute(.pcodeInlineCodeFill, at: before.location, effectiveRange: nil) == nil
            {
                let kern = (result.attribute(.kern, at: before.location, effectiveRange: nil) as? CGFloat) ?? 0
                result.addAttribute(.kern, value: kern + outset, range: before)
            }
        }
        let start = result.length
        result.append(NSAttributedString(string: inlineCode.code, attributes: attrs))
        if result.length > start {
            let last = (result.string as NSString).rangeOfComposedCharacterSequence(at: result.length - 1)
            result.addAttribute(.kern, value: outset, range: last)
        }
    }

    mutating func visitInlineHTML(_ inlineHTML: InlineHTML) {
        // Security invariant: raw HTML is rendered as literal text.
        appendInlineText(inlineHTML.rawHTML)
    }

    mutating func visitLink(_ link: Link) {
        let previous = activeLinkURL
        linkDepth += 1
        if let dest = link.destination,
           let url = URL(string: dest),
           TranscriptMarkdown.isAllowedLinkURL(url)
        {
            activeLinkURL = url
        } else {
            activeLinkURL = nil
        }
        descendInto(link)
        linkDepth -= 1
        activeLinkURL = previous
    }

    mutating func visitImage(_ image: Image) {
        let alt = image.plainText
        let source = image.source ?? ""
        if let path = MarkdownImage.localPath(source) {
            let start = result.length
            // A relative reference is still useful in a surface with no session directory.
            let relative = !path.hasPrefix("/") && !path.hasPrefix("~/")
            appendInlineText(alt.isEmpty ? path : (relative ? "\(alt) (\(path))" : alt))
            result.addAttribute(MarkdownImage.pathKey, value: path,
                                range: NSRange(location: start, length: result.length - start))
        } else if linkDepth == 0, let url = URL(string: source),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
            // Remote images are links, never requests. A wrapping link takes precedence.
            activeLinkURL = url
            appendInlineText(alt.isEmpty ? source : alt)
            activeLinkURL = nil
        } else {
            appendInlineText(alt.isEmpty ? "[image]" : "[\(alt)]")
        }
    }

    private mutating func appendInlineText(_ string: String) {
        guard !string.isEmpty else { return }
        var font = typography.proseNSFont(
            scale: currentScale,
            weight: effectiveWeight,
            italic: italicDepth > 0)
        if typography.style == .mono {
            // Prose set in the code font: keep `!=` / `->` literal there too.
            font = TypographySnapshot.withoutLigatures(font)
        }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: effectiveForeground,
        ]
        if strikethroughDepth > 0 {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if let url = activeLinkURL ?? pathLinkURL {
            // Accent colour marks links; no permanent underline.
            attrs[.link] = url
        }
        result.append(NSAttributedString(string: string, attributes: attrs))
    }
}

// MARK: - Vertical rhythm

extension TranscriptMarkdown {
    /// Space after a top-level prose paragraph (~0.78em: 11pt at 14pt, 12pt at 15pt).
    static func paragraphSpacing(fontSize: CGFloat) -> CGFloat {
        (fontSize * 0.78).rounded()
    }

    /// Space above and below a heading: clearly more above than below so it binds to its
    /// section (at 14pt: 20/6 for H1-H2, 15/5 for H3-H6).
    static func headingSpacing(level: Int, fontSize: CGFloat) -> (before: CGFloat, after: CGFloat) {
        level <= 2
            ? ((fontSize * 1.43).rounded(), (fontSize * 0.43).rounded())
            : ((fontSize * 1.07).rounded(), (fontSize * 0.36).rounded())
    }

    // Top-level blocks are separate transcript rows and TextKit 2 drops a row's first
    // `paragraphSpacingBefore` and last `paragraphSpacing`, so the gaps between top-level
    // paragraphs and headings come from row `spacingAfter` instead. These are fixed at the
    // default font size: rows are flattened without typography and a font change doesn't
    // re-flatten, so the gaps stay put while the text inside each row scales.

    /// More than the space between two rows, so the paragraph after a table never reads as
    /// one more of them (nothing else closes a table off).
    static let tableSpacingAfter: CGFloat = 18

    /// Row `spacingAfter` for a table or a prose block: a heading's `after`, else the paragraph gap
    /// (8pt for a list/quote slice split around nested code, which stays list-tight).
    static func rowSpacingAfter(_ block: MarkdownBlock) -> CGFloat {
        if case .table = block { return tableSpacingAfter }
        if case .prose(_, _, let indent, _) = block, indent != .none { return 8 }
        let size = CGFloat(Typography.defaultSize)
        if let level = topLevelHeadingLevel(block) {
            return headingSpacing(level: level, fontSize: size).after
        }
        return paragraphSpacing(fontSize: size)
    }

    /// Minimum `spacingAfter` for the row just before `block` (same message) when `block`
    /// is a top-level heading, so the heading sits closer to its section than to the text
    /// above it; `nil` for anything else.
    static func rowSpacingBefore(_ block: MarkdownBlock) -> CGFloat? {
        guard let level = topLevelHeadingLevel(block) else { return nil }
        return headingSpacing(level: level, fontSize: CGFloat(Typography.defaultSize)).before
    }

    /// Level of a `.prose` block that is a single unindented ATX or setext heading.
    /// Parsed rather than pattern-matched, so a list item ending in a setext underline
    /// (or a `---` rule) isn't mistaken for a heading.
    static func topLevelHeadingLevel(_ block: MarkdownBlock) -> Int? {
        guard case .prose(let markdown, _, let indent, _) = block, indent == .none else { return nil }
        let children = Array(Document(parsing: markdown, options: []).children)
        guard children.count == 1, let heading = children.first as? Heading else { return nil }
        return heading.level
    }
}
