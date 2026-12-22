import Foundation

/// The sessions shown side by side in the Sessions space, left to right. The focused
/// column's session is the workspace's `selected` one, so commands, the inspector and the
/// window title always follow the column being used.
///
/// A column keeps its `id` while the session in it changes or it moves, which lets its
/// views (transcript, terminal, web view) stay mounted.
struct PCodeSessionSplit: Equatable {
    struct Column: Identifiable, Equatable {
        let id: UUID
        fileprivate(set) var paneID: UUID
        /// Its share of the width, relative to the other columns'.
        fileprivate(set) var weight: CGFloat = 1
    }

    static let maxColumns = 3
    static let minWidth: CGFloat = 340
    /// Characters of prose a column needs room for before another one may show beside it.
    /// Only decides how many columns fit; it never narrows the text in one.
    static let comfortableCharacters: Double = 72

    private(set) var columns: [Column] = []
    private(set) var focusedID: UUID?
    /// Only the focused column is on screen; the others keep their places.
    private(set) var zoomed = false

    var isSplit: Bool { columns.count > 1 }
    var paneIDs: [UUID] { columns.map(\.paneID) }
    private var focusedIndex: Int? { columns.firstIndex { $0.id == focusedID } }

    func contains(_ paneID: UUID) -> Bool { columns.contains { $0.paneID == paneID } }

    /// The workspace selected `paneID`: focus its column, or show it in the focused one.
    mutating func select(_ paneID: UUID?) {
        guard let paneID else { return self = .init() }
        if let column = columns.first(where: { $0.paneID == paneID }) {
            focusedID = column.id
        } else if let index = focusedIndex {
            columns[index].paneID = paneID
        } else {
            let column = Column(id: UUID(), paneID: paneID)
            columns = [column]
            focusedID = column.id
        }
    }

    /// Add `paneID` on the right without moving focus. A full split gives up its last
    /// unfocused column.
    mutating func open(_ paneID: UUID) {
        guard !columns.isEmpty, !contains(paneID) else { return }
        zoomed = false
        if columns.count >= Self.maxColumns, let index = columns.lastIndex(where: { $0.id != focusedID }) {
            columns[index].paneID = paneID
        } else {
            let average = columns.map(\.weight).reduce(0, +) / CGFloat(columns.count)
            columns.append(Column(id: UUID(), paneID: paneID, weight: average))
        }
    }

    /// Take `paneID`'s column out, and return the session to select when it had focus.
    @discardableResult
    mutating func remove(_ paneID: UUID) -> UUID? {
        guard isSplit, let index = columns.firstIndex(where: { $0.paneID == paneID }) else { return nil }
        let hadFocus = columns[index].id == focusedID
        columns.remove(at: index)
        if !isSplit { zoomed = false }
        guard hadFocus else { return nil }
        let next = columns[min(index, columns.count - 1)]
        focusedID = next.id
        return next.paneID
    }

    /// Keep only the columns whose session passes; the focused one always stays.
    mutating func retain(_ isIncluded: (UUID) -> Bool) {
        columns.removeAll { $0.id != focusedID && !isIncluded($0.paneID) }
        if !isSplit { zoomed = false }
    }

    /// The session `offset` columns from the focused one, or nil past either end.
    func neighbour(_ offset: Int) -> UUID? {
        guard let index = focusedIndex, columns.indices.contains(index + offset) else { return nil }
        return columns[index + offset].paneID
    }

    /// Swap the focused column with its neighbour.
    mutating func moveFocused(_ offset: Int) {
        guard let index = focusedIndex, columns.indices.contains(index + offset) else { return }
        columns.swapAt(index, index + offset)
    }

    /// Drop column `id` into `target`'s place, sliding the ones between along.
    mutating func move(_ id: UUID, onto target: UUID) {
        guard id != target, let from = columns.firstIndex(where: { $0.id == id }),
              let to = columns.firstIndex(where: { $0.id == target }) else { return }
        columns.insert(columns.remove(at: from), at: to)
    }

    /// Every column moves one place right; the last comes round to the front.
    mutating func rotate() {
        guard isSplit else { return }
        columns.insert(columns.removeLast(), at: 0)
    }

    mutating func toggleZoom() { zoomed = isSplit && !zoomed }

    mutating func equalize() {
        for index in columns.indices { columns[index].weight = 1 }
    }

    // MARK: Layout

    /// The columns on screen in `width`: always the focused one, plus as many as fit at
    /// `comfortable` each. The rest wait out of sight until there is room. `minimum` is
    /// how many to show even when they are tight.
    func visible(in width: CGFloat, comfortable: CGFloat, minimum: Int = 2) -> [Column] {
        if zoomed { return columns.filter { $0.id == focusedID } }
        let limit = max(minimum, Int(width / max(1, comfortable)))
        var shown = columns
        while shown.count > limit, let index = shown.lastIndex(where: { $0.id != focusedID }) {
            shown.remove(at: index)
        }
        return shown
    }

    /// Widths for `shown` in `total`, less `gap` between each pair.
    static func widths(of shown: [Column], in total: CGFloat, gap: CGFloat) -> [CGFloat] {
        guard !shown.isEmpty else { return [] }
        let count = CGFloat(shown.count)
        let available = max(0, total - gap * (count - 1))
        let floor = min(minWidth, available / count)
        let sum = shown.map(\.weight).reduce(0, +)
        // Give each its minimum, then share out what's left by how far past it each wants to be.
        let wanted = shown.map { max(0, available * $0.weight / sum - floor) }
        let spare = available - floor * count
        let wantedSum = wanted.reduce(0, +)
        return wanted.map { floor + (wantedSum > 0 ? spare * $0 / wantedSum : spare / count) }
    }

    /// Move the divider after `shown[index]` so that column is `width` wide. Only the two
    /// columns beside the divider change.
    mutating func resize(_ shown: [Column], after index: Int, to width: CGFloat, in total: CGFloat, gap: CGFloat) {
        let widths = Self.widths(of: shown, in: total, gap: gap)
        guard widths.indices.contains(index + 1) else { return }
        let pair = widths[index] + widths[index + 1]
        let floor = min(Self.minWidth, pair / 2)
        let left = min(pair - floor, max(floor, width))
        var next = widths
        next[index] = left
        next[index + 1] = pair - left
        let sum = next.reduce(0, +)
        guard sum > 0 else { return }
        // Hidden columns keep their weights on the same scale as the ones on screen.
        let scale = shown.map(\.weight).reduce(0, +)
        for (column, width) in zip(shown, next) {
            guard let at = columns.firstIndex(where: { $0.id == column.id }) else { continue }
            columns[at].weight = scale * width / sum
        }
    }

    // MARK: Saving

    var weights: [CGFloat] { columns.map(\.weight) }

    /// Rebuild a saved split around the already selected session. Sessions that no longer
    /// resolve are left out.
    static func restored(_ saved: [(paneID: UUID, weight: CGFloat)], selected: UUID) -> Self {
        var split = Self()
        var seen = Set<UUID>()
        for entry in saved where seen.insert(entry.paneID).inserted && split.columns.count < maxColumns {
            split.columns.append(Column(
                id: UUID(), paneID: entry.paneID, weight: entry.weight.isFinite ? max(0.05, entry.weight) : 1))
        }
        guard split.contains(selected) else {
            split = Self()
            split.select(selected)
            return split
        }
        split.select(selected)
        return split
    }
}
