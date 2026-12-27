import SwiftUI
import UIKit

/// Markdown at phone width: lists hang, tables take the layout that fits, charts are drawn,
/// and long code folds.
struct MarkdownText: View {
    let markdown: String
    /// More of it is still to come.
    var isStreaming = false

    var body: some View {
        let blocks = MarkdownBlock.parse(markdown, isStreaming: isStreaming)
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                view(of: block, isFirst: index == 0, isGrowing: isStreaming && index == blocks.count - 1)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(of block: MarkdownBlock, isFirst: Bool, isGrowing: Bool) -> some View {
        switch block {
        case .text(let text):
            Text(Self.inline(text)).lineSpacing(2)
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(level < 3 ? .title3.weight(.semibold) : .headline)
                .padding(.top, isFirst ? 0 : 7)
                .accessibilityAddTraits(.isHeader)
        case .list(let items):
            ListBlock(items: items)
        case .table(let table):
            TableBlock(table: table, isGrowing: isGrowing).equatable()
        case .code(let language, let code, let isOpen):
            if language.lowercased() == "chart", isOpen && isStreaming {
                ChartPlaceholder()
            } else if language.lowercased() == "chart", let spec = ChartSpec(code: code) {
                ChartBlock(spec: spec, source: code)
            } else {
                CodeBlock(language: language, code: code)
            }
        case .quote(let text):
            Text(Self.inline(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color(.separator)).frame(width: 3)
                }
        case .rule:
            Divider()
        }
    }

    nonisolated static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var result = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            // Monospace looks larger than the text around it at the same size.
            result[run.range].font = .callout.monospaced()
            result[run.range].backgroundColor = Color(.tertiarySystemFill)
        }
        return result
    }
}

private struct ListBlock: View {
    let items: [MarkdownBlock.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.marker)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 12, alignment: .trailing)
                    Text(MarkdownText.inline(item.text)).lineSpacing(2)
                }
                .padding(.leading, CGFloat(min(item.depth, 4)) * 18)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct CodeBlock: View {
    private static let foldedLines = 18

    let language: String
    let code: String
    @State private var isOpen = false
    @State private var isCopied = false

    var body: some View {
        let lines = code.components(separatedBy: "\n")
        let isFolded = !isOpen && lines.count > Self.foldedLines + 4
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
                Text(isFolded ? lines.prefix(Self.foldedLines).joined(separator: "\n") : code)
                    .font(.footnote.monospaced())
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
    case quote(String)
    case rule

    /// While `isStreaming`, what can't be told yet (a table's header, a fence's language, half
    /// a row) waits, instead of showing as something else first.
    static func parse(_ markdown: String, isStreaming: Bool = false) -> [MarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var text: [String] = []
        /// The columns the open list's levels start at.
        var indents: [Int] = []
        var isAfterBlank = false
        var index = 0

        func flush() {
            if !text.isEmpty { blocks.append(.text(text.joined(separator: "\n"))) }
            text = []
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
                blocks.append(.code(String(language), code.joined(separator: "\n"), isOpen: isOpen))
            } else if trimmed.isEmpty {
                flush()
                isAfterBlank = true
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
                let quoted = trimmed.drop { $0 == ">" }.trimmingCharacters(in: .whitespaces)
                if case .quote(let open)? = blocks.last, !isAfterBlank {
                    blocks[blocks.count - 1] = .quote(open + "\n" + quoted)
                } else {
                    blocks.append(.quote(quoted))
                }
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
        flush()
        return blocks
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
