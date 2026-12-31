import Foundation

extension MarkdownTableCell {
    /// Its text without the backticks around code, which the parser's plain text keeps.
    var words: String { plainText.replacingOccurrences(of: "`", with: "") }
}

extension MarkdownTable {
    /// Whether another order would show anything.
    var isSortable: Bool { !headers.isEmpty && rows.count > 1 }

    /// The table with its rows as the reader sorted them.
    func sorted(by sort: TableSort?) -> MarkdownTable {
        guard let sort, isSortable, headers.indices.contains(sort.column) else { return self }
        let cells = rows.map { sort.column < $0.count ? $0[sort.column].words : "" }
        return MarkdownTable(headers: headers, alignments: alignments, rows: sort.order(of: cells).map { rows[$0] })
    }

    /// A column's name, to say aloud.
    func name(ofColumn column: Int) -> String {
        let name = headers.indices.contains(column) ? headers[column].words : ""
        return name.isEmpty ? "column \(column + 1)" : name
    }
}

/// A table in the forms it can be copied as.
extension MarkdownTable {
    /// The table as Markdown, for pasting into another document.
    var markdown: String {
        let columnCount = max(headers.count, rows.map(\.count).max() ?? 0)
        func line(_ cells: [String]) -> String {
            let filled = cells + Array(repeating: "", count: max(0, columnCount - cells.count))
            return "| \(filled.joined(separator: " | ")) |"
        }
        // The parser can give back a pipe inside a cell without its backslash.
        func cells(_ row: [MarkdownTableCell]) -> [String] {
            row.map {
                $0.markdown.replacingOccurrences(of: "\\|", with: "|").replacingOccurrences(of: "|", with: "\\|")
            }
        }
        let rule = (0..<columnCount).map { column in
            switch column < alignments.count ? alignments[column] : .natural {
            case .natural: "---"
            case .left: ":---"
            case .center: ":---:"
            case .right: "---:"
            }
        }
        return ([line(cells(headers)), line(rule)] + rows.map { line(cells($0)) }).joined(separator: "\n")
    }

    /// The table's text as comma-separated values (RFC 4180), for a spreadsheet.
    var csv: String {
        func field(_ cell: MarkdownTableCell) -> String {
            let text = cell.words
            guard text.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return text }
            return "\"\(text.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return ([headers] + rows).filter { !$0.isEmpty }
            .map { $0.map(field).joined(separator: ",") }
            .joined(separator: "\n")
    }
}
