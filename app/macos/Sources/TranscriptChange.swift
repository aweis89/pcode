import CoreGraphics

/// Which rows a new projection changes, found by comparing it with the rows on display from
/// both ends: everything outside `oldRows`/`newRows` stays exactly as it is.
///
/// Runs on every streamed update, so it only holds counts and never copies rows.
struct TranscriptChange: Equatable {
    /// Rows at the start that stay.
    let prefix: Int
    /// Rows at the end that stay.
    let suffix: Int
    let oldCount: Int
    let newCount: Int

    /// `knownPrefix` rows are already known to match and are not compared again.
    init(from old: [TranscriptItem], to new: [TranscriptItem], knownPrefix: Int = 0) {
        oldCount = old.count
        newCount = new.count
        var prefix = knownPrefix
        while prefix < oldCount && prefix < newCount && Self.rowsMatch(old[prefix], new[prefix]) {
            prefix += 1
        }
        var suffix = 0
        while suffix < (oldCount - prefix) && suffix < (newCount - prefix)
            && Self.rowsMatch(old[oldCount - 1 - suffix], new[newCount - 1 - suffix])
        {
            suffix += 1
        }
        self.prefix = prefix
        self.suffix = suffix
    }

    /// The replaced rows, by their old and new indices.
    var oldRows: Range<Int> { prefix..<(oldCount - suffix) }
    var newRows: Range<Int> { prefix..<(newCount - suffix) }

    var isEmpty: Bool { oldRows.isEmpty && newRows.isEmpty }
    /// As many rows as before, so each is compared with the one it replaces.
    var isInPlace: Bool { oldRows.count == newRows.count }

    /// Whether two rows show the same thing.
    static func rowsMatch(_ lhs: TranscriptItem, _ rhs: TranscriptItem) -> Bool {
        guard lhs.id == rhs.id,
              lhs.kind == rhs.kind,
              lhs.depth == rhs.depth,
              abs(lhs.spacingAfter - rhs.spacingAfter) < 0.001
        else { return false }
        if case .tool(let aCall, let aExp) = lhs.payload, case .tool(let bCall, let bExp) = rhs.payload {
            return aExp == bExp && aCall == bCall
        }
        if case .toolGroup(let a) = lhs.payload, case .toolGroup(let b) = rhs.payload {
            return a == b
        }
        // Projected notes (headings, timeline markers) carry no revision: their text is all they are.
        if case .note(let a, let aTone) = lhs.payload, case .note(let b, let bTone) = rhs.payload,
           aTone.isProjected || bTone.isProjected
        {
            return aTone == bTone && a == b
        }
        if case .editFold(let a) = lhs.payload, case .editFold(let b) = rhs.payload {
            return a == b
        }
        if case .narration(let a) = lhs.payload, case .narration(let b) = rhs.payload {
            return a == b
        }
        if case .thinking(let a) = lhs.payload, case .thinking(let b) = rhs.payload, a.steps != nil || b.steps != nil {
            return a == b
        }
        return lhs.revision == rhs.revision
    }

    /// What an in-place change does to one row.
    enum RowUpdate: Equatable {
        case keep
        /// The same row with new content, at the revision to store.
        case update(TranscriptItem)
        /// Another row takes its place.
        case replace(TranscriptItem)
    }

    static func rowUpdate(from old: TranscriptItem, to new: TranscriptItem) -> RowUpdate {
        if rowsMatch(old, new) { return .keep }
        guard old.id == new.id && old.kind == new.kind else { return .replace(new) }
        // Only synthetic rows (compared by payload equality, not
        // revision) bump their revision locally; raw-backed items keep
        // their own revision so `rawItems` and `items` never drift and break
        // minimal prefix/suffix diffing.
        return .update(new.isProjectionOnly ? new.revised(after: old) : new)
    }

    /// Where the first unchanged row below the change sits, when the change is wholly above
    /// `viewportTop`; nil when some of it is on screen or nothing follows it.
    /// `entries` is the layout before the change.
    func tailTop(ifAbove viewportTop: CGFloat, in entries: [TranscriptLayoutEngine.Entry]) -> CGFloat? {
        guard suffix > 0, entries.indices.contains(oldRows.upperBound) else { return nil }
        let tailTop = entries[oldRows.upperBound].yOffset
        let changeBottom: CGFloat
        if let last = oldRows.last {
            changeBottom = entries[last].yOffset + entries[last].height
        } else {
            changeBottom = tailTop
        }
        return changeBottom <= viewportTop + 0.5 ? tailTop : nil
    }
}

extension TranscriptItem {
    /// This row counted as a later revision of `old`.
    func revised(after old: TranscriptItem) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: payload,
            spacingAfter: spacingAfter,
            revision: max(revision, old.revision &+ 1),
            depth: depth,
            turnID: turnID,
            isMainTurnPrompt: isMainTurnPrompt,
            promptSource: promptSource)
    }
}
