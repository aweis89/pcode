import Foundation

/// How a Markdown table's column lines up.
enum ColumnAlignment: Equatable, Sendable {
    /// No alignment given in the Markdown: left, or right for a column of numbers.
    case natural
    case left
    case center
    case right

    /// Each column's alignment, given its body cells' plain text. One the Markdown leaves
    /// unaligned is right-aligned when every cell in it that isn't a placeholder is a number
    /// (optionally with a sign, comparator, currency or known unit), so figures line up by
    /// magnitude; otherwise it is left-aligned.
    static func resolved(_ declared: [ColumnAlignment], rows: [[String]], count: Int) -> [ColumnAlignment] {
        (0..<count).map { column in
            let alignment = column < declared.count ? declared[column] : .natural
            guard alignment == .natural else { return alignment }
            return isNumeric(rows.compactMap { column < $0.count ? $0[column] : nil }) ? .right : .left
        }
    }

    static func isNumeric(_ cells: [String]) -> Bool {
        let cells = cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !placeholders.contains($0) }
        return !cells.isEmpty && cells.allSatisfy { cell in
            number.firstMatch(in: cell, range: NSRange(location: 0, length: (cell as NSString).length)) != nil
        }
    }

    /// A cell's number, and what it is a number of.
    struct Figure: Equatable {
        let amount: Double
        let currency: String, unit: String
        /// What a rate is measured against: the `s` of `MB/s`.
        let per: String
    }

    /// Nil for a cell that isn't one number, or whose commas might be a decimal point: `1,5`.
    static func figure(_ cell: String) -> Figure? {
        let text = cell.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        guard let match = number.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length)) else { return nil }
        func part(_ index: Int) -> String {
            match.range(at: index).location == NSNotFound ? "" : text.substring(with: match.range(at: index))
        }
        let written = part(3)
        guard !written.contains(",") || written.range(
            of: #"^\d{1,3}(?:,\d{2,3})*,\d{3}(?:\.\d+)?$"#, options: .regularExpression) != nil,
            let size = Double((written + part(4)).filter { $0 != "," && $0 != "_" }.replacingOccurrences(of: "−", with: "-"))
        else { return nil }
        let unit = part(5).split(separator: "/", maxSplits: 1).map(String.init)
        return Figure(
            amount: ["-", "−"].contains(part(1)) ? -size : size, currency: part(2),
            unit: unit.first ?? "", per: unit.count > 1 ? unit[1] : "")
    }

    static let placeholders: Set<String> = ["-", "–", "—", "−"]

    /// Whether `text` alone names a unit figures come in: `ms`, `%`, `$M`, `tok/s`.
    static func isUnit(_ text: String) -> Bool {
        // "Option (B)" is a choice far more often than bytes.
        text.uppercased() != "B" && text.range(
            of: "^(?:[$€£¥](?:\(unit))?(?:/[a-z]{1,5})?|\(unit)|[A-Za-z]{1,6}/(?:s|sec|min|h|hr|d|day|mo|yr))$",
            options: .regularExpression) != nil
    }

    private static let unit = #"(?:%|×|x|°[CF]?|KiB|MiB|GiB|TiB|PiB|KB|MB|GB|TB|PB|kb|mb|gb|tb|B|b|k|K|M|G|T|ns|us|µs|μs|ms|sec|min|hr|wk|mo|yr|s|m|h|d|w|y|Hz|kHz|MHz|GHz|bps|bp|pp|fps|rps|qps|ops|px|pt|dp|em|rem|ch|vh|vw)(?:/(?:ns|us|µs|μs|ms|sec|min|hr|mo|yr|s|m|h|d|w|y|px|pt|req|op|ops|B|KB|MB|GB))?"#

    /// Its parts: the sign, the currency, the digits, the exponent and the unit.
    private static let number: NSRegularExpression = {
        let pattern = #"^(>=|<=|[+\-−±~≈<>≤≥])?\s*([$€£¥])?(\d[\d,_]*(?:\.\d+)?|\.\d+)([eE][+\-−]?\d+)?(?:\s*("# + unit + #"))?$"#
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: pattern)
    }()
}
