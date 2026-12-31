import Foundation

/// The column a reader sorted a table by. Only a way of looking: the table stays as written.
struct TableSort: Equatable, Sendable {
    let column: Int
    var isDescending = false

    var direction: String { isDescending ? "descending" : "ascending" }

    /// What a click on `column`'s heading leads to: up, down, then as written.
    static func after(_ current: TableSort?, clicking column: Int) -> TableSort? {
        guard let current, current.column == column else { return TableSort(column: column) }
        return current.isDescending ? nil : TableSort(column: column, isDescending: true)
    }

    /// The rows in the order to show them, given this column's cell in each. Those alike keep
    /// their written order, and empty ones come last either way.
    func order(of cells: [String]) -> [Int] {
        let cells = cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let filled = cells.indices.filter { !Self.isEmpty(cells[$0]) }
        let empty = cells.indices.filter { Self.isEmpty(cells[$0]) }
        let amounts = Self.amounts(filled.map { cells[$0] }).map { Dictionary(uniqueKeysWithValues: zip(filled, $0)) }
        func compare(_ a: Int, _ b: Int) -> ComparisonResult {
            if let one = amounts?[a], let other = amounts?[b] {
                return one < other ? .orderedAscending : one > other ? .orderedDescending : .orderedSame
            }
            return cells[a].localizedStandardCompare(cells[b])
        }
        return filled.sorted { a, b in
            switch compare(a, b) {
            case .orderedSame: a < b
            case .orderedAscending: !isDescending
            case .orderedDescending: isDescending
            }
        } + empty
    }

    private static func isEmpty(_ cell: String) -> Bool {
        cell.isEmpty || ColumnAlignment.placeholders.contains(cell) || cell.lowercased() == "n/a"
    }

    // MARK: Numbers

    /// What each cell comes to in one unit, or nil unless that is clear for all of them.
    private static func amounts(_ cells: [String]) -> [Double]? {
        var figures: [ColumnAlignment.Figure] = []
        for cell in cells {
            guard let figure = ColumnAlignment.figure(cell) else { return nil }
            figures.append(figure)
        }
        // Nothing is nothing in any unit.
        let telling = figures.filter { $0.amount != 0 }
        guard Set(telling.map(\.currency)).count <= 1, Set(telling.map(\.per)).count <= 1 else { return nil }
        let units = Set(telling.map(\.unit))
        if units.count <= 1 { return figures.map(\.amount) }
        // In money a B is a billion. Elsewhere it may as well be a byte: `512B`, `4K`.
        let isMoney = telling.contains { !$0.currency.isEmpty }
        guard let sizes = (isMoney ? [money] : scales).first(where: { units.isSubset(of: $0.keys) }) else { return nil }
        return figures.map { $0.amount * (sizes[$0.unit] ?? 1) }
    }

    private static let money: [String: Double] = ["": 1, "k": 1e3, "K": 1e3, "M": 1e6, "B": 1e9, "T": 1e12]

    /// Units that measure the same thing, and how large each is.
    private static let scales: [[String: Double]] = [
        ["": 1, "k": 1e3, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12],
        ["B": 1, "KB": 1e3, "kb": 1e3, "MB": 1e6, "mb": 1e6, "GB": 1e9, "gb": 1e9, "TB": 1e12, "tb": 1e12, "PB": 1e15,
         "KiB": 1024, "MiB": 1_048_576, "GiB": 1_073_741_824, "TiB": 1_099_511_627_776, "PiB": 1_125_899_906_842_624],
        ["ns": 1e-9, "us": 1e-6, "µs": 1e-6, "μs": 1e-6, "ms": 1e-3, "s": 1, "sec": 1, "m": 60, "min": 60, "h": 3600, "hr": 3600,
         "d": 86400, "w": 604_800, "wk": 604_800, "mo": 2_629_800, "y": 31_557_600, "yr": 31_557_600],
        ["Hz": 1, "kHz": 1e3, "MHz": 1e6, "GHz": 1e9],
    ]
}
