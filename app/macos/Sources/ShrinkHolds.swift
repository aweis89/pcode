import CoreGraphics

/// Answers never jump upward.
///
/// Hard rule: answer text on screen never moves up because a row above it got shorter
/// on its own (a tool settling, an opened command's result being shorter than what it
/// streamed, thinking folding). Pinned to the bottom the view holds its origin on a shrink (it
/// never scrolls backward), so a visible row shrinking would pull everything below it up.
/// Instead the row keeps its height, with the difference as space below its content, until it is
/// off screen or no answer text below it is in view; then it shrinks where nobody sees it, under
/// the usual scroll compensation. The reader expanding or collapsing a row is exempt.
///
/// Decides which rows keep their height; the transcript measures them and lays them out.
final class ShrinkHolds {
    typealias Entry = TranscriptLayoutEngine.Entry

    /// Rows kept taller than their content.
    private var heldIDs: Set<String> = []
    /// Rows whose next height change is free: the reader just expanded or collapsed them, or
    /// the live heading left them.
    private var freeIDs: Set<String> = []

    var isEmpty: Bool { heldIDs.isEmpty }

    func isHolding(_ rowID: String) -> Bool { heldIDs.contains(rowID) }

    func rowsReplaced() {
        heldIDs.removeAll(keepingCapacity: false)
        freeIDs.removeAll(keepingCapacity: false)
    }

    func readerResized(_ rowID: String) { freeIDs.insert(rowID) }

    /// The live heading left the row, which gives back the spinner's line. Only work was under
    /// it, so any answer text below arrived in the same pass and has not been seen yet.
    func headingLeft(_ rowID: String) { freeIDs.insert(rowID) }

    /// Row `index` now measures `measured`: whether it stays at the height it has instead.
    func holds(
        _ index: Int, measured: CGFloat, rows: [TranscriptItem], entries: [Entry],
        viewportTop: CGFloat, viewportHeight: CGFloat
    ) -> Bool {
        let id = rows[index].id
        let holds = shouldHold(
            index, measured: measured, rows: rows, entries: entries,
            viewportTop: viewportTop, viewportHeight: viewportHeight)
        freeIDs.remove(id)
        if holds {
            heldIDs.insert(id)
        } else {
            heldIDs.remove(id)
        }
        return holds
    }

    private func shouldHold(
        _ index: Int, measured: CGFloat, rows: [TranscriptItem], entries: [Entry],
        viewportTop: CGFloat, viewportHeight: CGFloat
    ) -> Bool {
        guard viewportHeight > 0, entries.indices.contains(index) else { return false }
        let row = rows[index], before = entries[index]
        // A first measurement only corrects an estimate; it was never shown at that height.
        guard before.isMeasured, measured < before.height - 0.5,
              heldIDs.contains(row.id) || Self.mayHold(row.kind), !freeIDs.contains(row.id),
              before.yOffset + before.height > viewportTop + 0.5
        else { return false }
        return Self.answerTextVisible(
            below: index, rows: rows, entries: entries, viewportTop: viewportTop, viewportHeight: viewportHeight)
    }

    /// Let go of the rows that can shrink without moving answer text on screen, returning
    /// where they are, to be measured again.
    func release(
        rows: [TranscriptItem], entries: [Entry], index: (_ rowID: String) -> Int?,
        viewportTop: CGFloat, viewportHeight: CGFloat
    ) -> [Int] {
        guard !heldIDs.isEmpty else { return [] }
        var released: [Int] = []
        for id in heldIDs {
            guard let row = index(id), entries.indices.contains(row) else {
                heldIDs.remove(id)
                continue
            }
            let entry = entries[row]
            if entry.yOffset + entry.height > viewportTop + 0.5,
               Self.answerTextVisible(
                   below: row, rows: rows, entries: entries, viewportTop: viewportTop, viewportHeight: viewportHeight)
            {
                continue
            }
            heldIDs.remove(id)
            released.append(row)
        }
        return released
    }

    /// Row kinds whose height changes on their own (state, not reading) and may be held.
    private static func mayHold(_ kind: TranscriptItem.Kind) -> Bool {
        switch kind {
        case .tool, .toolGroup, .diff, .thinking, .status, .note: return true
        default: return false
        }
    }

    /// Whether answer text below row `index` is in the viewport.
    static func answerTextVisible(
        below index: Int, rows: [TranscriptItem], entries: [Entry],
        viewportTop: CGFloat, viewportHeight: CGFloat
    ) -> Bool {
        let viewportBottom = viewportTop + viewportHeight
        var j = index + 1
        while j < rows.count, j < entries.count {
            let entry = entries[j]
            if entry.yOffset >= viewportBottom { return false }
            if entry.yOffset + entry.height > viewportTop, rows[j].kind.isAnswerText { return true }
            j += 1
        }
        return false
    }
}
