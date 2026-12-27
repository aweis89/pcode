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

    private static let placeholders: Set<String> = ["-", "–", "—", "−"]

    /// Whether `text` alone names a unit figures come in: `ms`, `%`, `$M`, `tok/s`.
    static func isUnit(_ text: String) -> Bool {
        // "Option (B)" is a choice far more often than bytes.
        text.uppercased() != "B" && text.range(
            of: "^(?:[$€£¥](?:\(unit))?(?:/[a-z]{1,5})?|\(unit)|[A-Za-z]{1,6}/(?:s|sec|min|h|hr|d|day|mo|yr))$",
            options: .regularExpression) != nil
    }

    private static let unit = #"(?:%|×|x|°[CF]?|KiB|MiB|GiB|TiB|PiB|KB|MB|GB|TB|PB|kb|mb|gb|tb|B|b|k|K|M|G|T|ns|us|µs|μs|ms|sec|min|hr|wk|mo|yr|s|m|h|d|w|y|Hz|kHz|MHz|GHz|bps|bp|pp|fps|rps|qps|ops|px|pt|dp|em|rem|ch|vh|vw)(?:/(?:ns|us|µs|μs|ms|sec|min|hr|mo|yr|s|m|h|d|w|y|px|pt|req|op|ops|B|KB|MB|GB))?"#

    private static let number: NSRegularExpression = {
        let pattern = #"^(?:>=|<=|[+\-−±~≈<>≤≥])?\s*[$€£¥]?(?:\d[\d,_]*(?:\.\d+)?|\.\d+)(?:[eE][+\-−]?\d+)?(?:\s*"# + unit + #")?$"#
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: pattern)
    }()
}
