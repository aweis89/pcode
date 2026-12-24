import Foundation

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
            // The parser's plain text keeps the backticks around code.
            let text = cell.plainText.replacingOccurrences(of: "`", with: "")
            guard text.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return text }
            return "\"\(text.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return ([headers] + rows).filter { !$0.isEmpty }
            .map { $0.map(field).joined(separator: ",") }
            .joined(separator: "\n")
    }
}
