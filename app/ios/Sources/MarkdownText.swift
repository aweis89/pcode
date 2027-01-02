import SwiftUI
import UIKit

/// Markdown at phone width: lists hang, tables take the layout that fits, charts are drawn,
/// files on the Mac show, and long code folds.
struct MarkdownText: View, Equatable {
    let markdown: String
    /// More of it is still to come.
    let isStreaming: Bool
    /// What the Mac says of the files it shows (`Row.media`).
    let media: [MediaFile]?
    /// The project's files its words name (`Row.sources`).
    let sources: [SourceReference]?
    @State private var stream: AnswerStream?

    init(markdown: String, isStreaming: Bool = false, media: [MediaFile]? = nil, sources: [SourceReference]? = nil) {
        (self.markdown, self.isStreaming, self.media, self.sources) = (markdown, isStreaming, media, sources)
        _stream = State(initialValue: isStreaming ? AnswerStream() : nil)
    }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.isStreaming == b.isStreaming && a.markdown == b.markdown && a.media == b.media
            && a.sources == b.sources
    }

    var body: some View {
        let blocks = isStreaming ? stream?.blocks(for: markdown) : nil
        BlockStack(blocks: blocks ?? MarkdownBlock.parse(markdown, isStreaming: isStreaming), isStreaming: isStreaming)
            .onChange(of: isStreaming) { _, running in
                if running {
                    stream?.reveal.stop()
                    stream = AnswerStream()
                } else {
                    stream?.reveal.finishText()
                }
            }
            .environment(\.answerReveal, stream?.reveal)
            .textSelection(.enabled)
            .environment(\.answerFiles, AnswerFiles(media, isStreaming: isStreaming))
            .environment(\.sourceLinks, SourceLinks(sources))
    }

    /// `codeFont` is a step below the text it is in: monospace looks larger at the same size.
    nonisolated static func inline(_ text: String, codeFont: Font = .callout.monospaced()) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var result = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].font = codeFont
            result[run.range].backgroundColor = Color(.tertiarySystemFill)
        }
        return result
    }
}

/// Blocks one under the other: an answer's, or those in a quote.
private struct BlockStack: View {
    let blocks: [MarkdownBlock]
    let isStreaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                RenderedBlock(block: block, isFirst: index == 0, isGrowing: isStreaming && index == blocks.count - 1)
                    .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Like the Mac's block diff, keep settled blocks out of inline parsing and figure
/// construction. Compare the parsed value: new lines can reinterpret an earlier block.
struct RenderedBlock: View, Equatable {
    let block: MarkdownBlock
    let isFirst: Bool
    let isGrowing: Bool
    @Environment(\.thoughtIndent) private var thoughtIndent

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.block == b.block && a.isFirst == b.isFirst && a.isGrowing == b.isGrowing
    }

    var body: some View {
        switch block {
        // These are written out, and a list's markers each wait for their own turn.
        case .text, .heading, .list: content
        default: content.revealsInTurn()
        }
    }

    @ViewBuilder private var content: some View {
        switch block {
        case .text(let text):
            TranscriptText(
                text: MarkdownText.inline(text), spacing: 2, firstLineIndent: isFirst ? thoughtIndent ?? 0 : 0)
        case .heading(let level, let text):
            TranscriptText(text: MarkdownText.inline(text), style: level < 3 ? .title3 : .headline, weight: .semibold)
                .padding(.top, isFirst ? 0 : 7)
                .accessibilityAddTraits(.isHeader)
        case .list(let items):
            ListBlock(items: items)
        case .table(let table):
            TableBlock(table: table, isGrowing: isGrowing).equatable()
        case .code(let language, let code, let isOpen):
            if language.lowercased() == "chart", isOpen && isGrowing {
                ChartPlaceholder()
            } else if language.lowercased() == "chart", let spec = ChartSpec(code: code) {
                ChartBlock(spec: spec, source: code).tracksNearness()
            } else if language.lowercased() == "compare", isOpen && isGrowing {
                MediaPlaceholder(caption: "Comparison", kind: .image)
            } else if language.lowercased() == "compare", let spec = ComparisonSpec(lines: ChartSpec.lines(of: code)) {
                AnswerComparison(spec: spec, language: language, code: code)
            } else if Drawing.isNamed(by: language), isOpen && isGrowing {
                DrawingPlaceholder()
            } else if !isOpen || language.lowercased() == "svg", let drawing = Drawing.of(language: String(language), code: code) {
                DrawingBlock(drawing: drawing).tracksNearness()
            } else {
                CodeBlock(language: language, code: code, isGrowing: isOpen && isGrowing)
            }
        case .quote(let callout, let blocks):
            QuoteBlock(callout: callout, blocks: blocks, isStreaming: isGrowing)
        case .file(let reference, let isAlone):
            AnswerFile(reference: reference, isAlone: isAlone)
        case .rule:
            Divider()
        }
    }
}

/// Keep file updates from invalidating unrelated blocks when media arrives or streaming ends.
private struct AnswerComparison: View {
    let spec: ComparisonSpec
    let language: String
    let code: String
    @Environment(\.answerFiles) private var files

    var body: some View {
        switch files.place(of: spec) {
        case .files(let files): ComparisonBlock(spec: spec, files: files).tracksNearness()
        case .expected: MediaPlaceholder(caption: spec.title, kind: .image)
        case nil: CodeBlock(language: language, code: code)
        }
    }
}

/// A quote, or a callout: its name, and text in the answer's own ink.
private struct QuoteBlock: View {
    let callout: MarkdownCallout?
    let blocks: [MarkdownBlock]
    let isStreaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let callout {
                Text(callout.title).font(.subheadline.weight(.semibold)).foregroundStyle(callout.color)
            }
            BlockStack(blocks: blocks, isStreaming: isStreaming)
                .environment(\.isBlockQuote, callout == nil)
                // Only a thought's own first line makes room for its label.
                .transformEnvironment(\.thoughtIndent) { if $0 != nil { $0 = 0 } }
                .foregroundStyle(callout == nil ? .secondary : .primary)
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            Capsule().fill(callout?.color ?? Color(.separator)).frame(width: 3)
        }
    }
}

private extension MarkdownCallout {
    /// The Mac app's colours, which are dark enough to read as text where the system's are not.
    var color: Color {
        switch self {
        case .note: .secondary
        case .tip: Self.color(dark: 0x5BCB7B, light: 0x1F7A3D)
        case .important: Self.color(dark: 0x998AF7, light: 0x6B54D9)
        case .warning: Self.color(dark: 0xF5A04A, light: 0xB45309)
        case .caution: Self.color(dark: 0xFF7B7B, light: 0xC62F35)
        }
    }

    private static func color(dark: UInt32, light: UInt32) -> Color {
        Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

private struct ListBlock: View {
    let items: [MarkdownBlock.Item]
    @Environment(\.answerFiles) private var files

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let (text, shown) = split(item.text)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.marker)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 12, alignment: .trailing)
                            .revealsInTurn()
                        TranscriptText(text: MarkdownText.inline(text), spacing: 2)
                    }
                    .accessibilityElement(children: .combine)
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, file in
                        AnswerFile(reference: file, isAlone: false).padding(.leading, 20).revealsInTurn()
                    }
                }
                .padding(.leading, CGFloat(min(item.depth, 4)) * 18)
            }
        }
    }

    /// An item's text and the files under it. With any that can't be shown it stays whole.
    private func split(_ text: String) -> (String, [MediaReference]) {
        let (rest, shown) = MediaReference.split(text)
        return shown.allSatisfy { files.place(of: $0) != nil } ? (rest, shown) : (text, [])
    }
}

private struct CodeBlock: View {
    private static let foldedLines = 18

    let language: String
    let code: String
    /// More of it is still to come.
    var isGrowing = false

    private struct Shown: Equatable {
        let text: String
        let isGrowing: Bool
    }

    @State private var isOpen = false
    @State private var isCopied = false
    @State private var colors: CodeColors?

    var body: some View {
        let lines = code.components(separatedBy: "\n")
        let isFolded = !isOpen && lines.count > Self.foldedLines + 4
        let shown = isFolded ? lines.prefix(Self.foldedLines).joined(separator: "\n") : code
        let source = PrismLanguage.named(language)
        let colors = CodeColors.known(of: shown, in: source) ?? colors
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = code
                    isCopied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        isCopied = false
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minHeight: 36)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            ScrollView(.horizontal) {
                TranscriptText(
                    text: AttributedString(shown), style: .footnote, monospaced: true,
                    colors: colors?.spans(for: shown) ?? [])
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
            if isFolded {
                Button("Show all \(lines.count) lines") { isOpen = true }
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
        }
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
        .task(id: Shown(text: shown, isGrowing: isGrowing)) {
            // Also when more has come since: these hold for what they were found in.
            if let found = await CodeColorer.shared.colors(of: shown, in: source, isGrowing: isGrowing) { self.colors = found }
        }
    }
}

enum MarkdownBlock: Equatable {
    struct Item: Equatable {
        var depth: Int
        /// `•`, `1.`, or a box for a task.
        var marker: String
        var text: String
    }

    struct Table: Equatable {
        var headers: [String]
        var alignments: [ColumnAlignment]
        var rows: [[String]]
    }

    case text(String)
    case heading(Int, String)
    case list([Item])
    case table(Table)
    /// Its language and text. Open until the line that ends it.
    case code(String, String, isOpen: Bool = false)
    /// What it holds, and the callout it is, if it is one.
    indirect case quote(MarkdownCallout?, [MarkdownBlock])
    /// A file on the Mac. `isAlone` unless its caption also shows, in the text above.
    case file(MediaReference, isAlone: Bool)
    case rule

    /// While `isStreaming`, what can't be told yet (a table's header, a fence's language, half
    /// a row, a link to a picture) waits, instead of showing as something else first.
    /// Within a quote (`isQuoted`), another quote is never a callout, as on the Mac.
    static func parse(
        _ markdown: String, isStreaming: Bool = false, isQuoted: Bool = false,
        settled: ((_ lines: Int, _ blocks: Int) -> Void)? = nil
    ) -> [MarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var text: [String] = []
        /// The columns the open list's levels start at.
        var indents: [Int] = []
        var isAfterBlank = false
        var index = 0

        func flush() {
            var spoken: [String] = [], within: [MediaReference] = []
            func endText() {
                if !spoken.isEmpty { blocks.append(.text(spoken.joined(separator: "\n"))) }
                blocks += within.map { .file($0, isAlone: false) }
                (spoken, within) = ([], [])
            }
            for line in text {
                if let files = MediaReference.alone(on: line) {
                    endText()
                    blocks += files.map { .file($0, isAlone: true) }
                } else {
                    spoken.append(line)
                    within += MediaReference.all(in: line).map(\.reference)
                }
            }
            endText()
            text = []
        }

        /// Take away a link to a file that the text so far ends in the middle of.
        func dropUnfinished() {
            guard isStreaming, lines.last?.isEmpty == false else { return }
            if let last = text.popLast() {
                let whole = MediaReference.withoutUnfinished(last)
                if !whole.allSatisfy(\.isWhitespace) { text.append(whole) }
            } else if case .list(var items)? = blocks.last {
                items[items.count - 1].text = MediaReference.withoutUnfinished(items[items.count - 1].text)
                blocks[blocks.count - 1] = .list(items)
            }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            index += 1
            // The start of a fence.
            if isStreaming, index == lines.count, ["`", "``", "~", "~~"].contains(trimmed) { break }
            // One with a backtick further on is code within a line.
            if trimmed.hasPrefix("~~~")
                || trimmed.hasPrefix("```") && !trimmed.drop(while: { $0 == "`" }).contains("`") {
                flush()
                if isStreaming, index == lines.count { break }
                let opening = index - 1
                let fence = String(trimmed.prefix { $0 == trimmed.first })
                var code: [String] = []
                var isOpen = true
                while index < lines.count {
                    let next = lines[index]
                    index += 1
                    let end = next.trimmingCharacters(in: .whitespaces)
                    // Closed by a line of at least as many of the same mark, and nothing
                    // else. One still open is still streaming in.
                    if end.hasPrefix(fence), end.allSatisfy({ $0 == fence.first }) {
                        isOpen = false
                        break
                    }
                    // As far in as its fence is, in a list.
                    let extra = next.prefix(indent).prefix { $0 == " " }.count
                    code.append(String(next.dropFirst(extra)))
                }
                let language = trimmed.dropFirst(fence.count).split(separator: " ").first ?? ""
                if isOpen, !isStreaming, !isQuoted, language == "svg",
                   let end = Drawing.missingFence(in: lines, opening: opening) {
                    blocks.append(.code("svg", lines[(opening + 1)..<end].joined(separator: "\n")))
                    index = end // Let the usual parser read the prose below the drawing.
                } else {
                    blocks.append(.code(String(language), code.joined(separator: "\n"), isOpen: isOpen))
                }
            } else if trimmed.isEmpty {
                flush()
                // A real blank line outside a fence ends the block. Lists are the
                // exception: another item or indented continuation still joins them.
                isAfterBlank = true
                if case .list = blocks.last { continue }
                if index < lines.count { settled?(index, blocks.count) }
                continue
            } else if let heading = trimmed.firstMatch(of: /^(#{1,6})\s+(.+?)(?:\s+#+)?$/) {
                flush()
                blocks.append(.heading(heading.1.count, String(heading.2)))
            } else if trimmed.firstMatch(of: /^([-*_])(?:\s*\1){2,}$/) != nil {
                flush()
                blocks.append(.rule)
            } else if let item = trimmed.firstMatch(of: /^([-*+]|\d{1,4}[.)])\s+(.*)$/) {
                flush()
                var items: [Item] = []
                if case .list(let open)? = blocks.last {
                    items = open
                    blocks.removeLast()
                } else {
                    indents = []
                }
                while let last = indents.last, indent < last { indents.removeLast() }
                if indents.last.map({ indent > $0 + 1 }) ?? true { indents.append(indent) }
                var marker = item.1.first!.isNumber ? String(item.1) : "•"
                var body = String(item.2)
                for (box, mark) in [("[ ] ", "☐"), ("[x] ", "☑"), ("[X] ", "☑")] where body.hasPrefix(box) {
                    marker = mark
                    body.removeFirst(box.count)
                }
                items.append(Item(depth: indents.count - 1, marker: marker, text: body))
                blocks.append(.list(items))
            } else if trimmed.hasPrefix(">") {
                flush()
                var quoted = [unquoted(trimmed)]
                while index < lines.count, case let next = lines[index].trimmingCharacters(in: .whitespaces),
                      next.hasPrefix(">") {
                    quoted.append(unquoted(next))
                    index += 1
                }
                // Its last line may have ended with nothing after it yet.
                let endsLine = index == lines.count - 1 && lines[index].isEmpty
                if endsLine { quoted.append("") }
                let isGrowing = isStreaming && (index == lines.count || endsLine)
                if let quote = quote(quoted, isStreaming: isGrowing, isQuoted: isQuoted) { blocks.append(quote) }
            } else if trimmed.contains("|"), index < lines.count, isDelimiter(lines[index]) {
                flush()
                let alignments = cells(lines[index]).map(alignment)
                index += 1
                var rows: [[String]] = []
                while index < lines.count, lines[index].contains("|") {
                    if !isStreaming || index < lines.count - 1 { rows.append(cells(lines[index])) }
                    index += 1
                }
                // The start of a row, before its first `|`. A longer one is text.
                if isStreaming, index == lines.count - 1, lines[index].count < 40 { index += 1 }
                blocks.append(.table(Table(headers: cells(trimmed), alignments: alignments, rows: rows)))
            } else if isStreaming, trimmed.hasPrefix("|"), index >= lines.count - 1,
                      lines[index...].allSatisfy({ $0.allSatisfy { "|-: \t".contains($0) } }) {
                // A table whose second line is still to come.
                flush()
                break
            } else if text.isEmpty, case .list(var items)? = blocks.last, !isAfterBlank || indent > 1 {
                // The rest of the item above.
                items[items.count - 1].text += (isAfterBlank ? "\n" : " ") + trimmed
                blocks[blocks.count - 1] = .list(items)
            } else {
                text.append(line)
            }
            isAfterBlank = false
        }
        dropUnfinished()
        flush()
        return blocks
    }

    /// `line` without its first `>`, still indented as it is inside the quote.
    private static func unquoted(_ line: String) -> String {
        let rest = line.dropFirst()
        return String(rest.first == " " ? rest.dropFirst() : rest)
    }

    /// The quote that `lines` make, or nil while there is nothing in it to show, or it may yet name a callout.
    private static func quote(_ lines: [String], isStreaming: Bool, isQuoted: Bool) -> MarkdownBlock? {
        let hasMore = lines.dropFirst().contains { !$0.allSatisfy(\.isWhitespace) }
        if isStreaming, !hasMore, !isQuoted {
            let start = lines[0].trimmingCharacters(in: .whitespaces).lowercased()
            if MarkdownCallout.allCases.contains(where: { "[!\($0.rawValue)]".hasPrefix(start) }) { return nil }
        }
        // As on GitHub, a marker with nothing under it stays text; so does one indented as code.
        let callout = hasMore && !isQuoted && !lines[0].hasPrefix("    ") ? MarkdownCallout(line: lines[0]) : nil
        let body = callout == nil ? lines : Array(lines.dropFirst())
        let blocks = parse(body.joined(separator: "\n"), isStreaming: isStreaming, isQuoted: true)
        return isStreaming && blocks.isEmpty ? nil : .quote(callout, blocks)
    }

    /// The `|---|:-:|` line under a table's header.
    private static func isDelimiter(_ line: String) -> Bool {
        line.contains("|") && line.contains("-")
            && line.allSatisfy { "|-: \t".contains($0) }
    }

    private static func alignment(_ cell: String) -> ColumnAlignment {
        switch (cell.hasPrefix(":"), cell.count > 1 && cell.hasSuffix(":")) {
        case (true, true): .center
        case (false, true): .right
        case (true, false): .left
        case (false, false): .natural
        }
    }

    private static func cells(_ line: String) -> [String] {
        var cells = [""]
        var isEscaped = false, isCode = false
        for character in line.trimmingCharacters(in: .whitespaces) {
            if isEscaped {
                cells[cells.count - 1] += character == "|" ? "|" : "\\\(character)"
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character == "|", !isCode {
                cells.append("")
            } else {
                if character == "`" { isCode.toggle() }
                cells[cells.count - 1].append(character)
            }
        }
        if isEscaped { cells[cells.count - 1] += "\\" }
        if cells.first?.isEmpty == true { cells.removeFirst() }
        if cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true, cells.count > 1 { cells.removeLast() }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
