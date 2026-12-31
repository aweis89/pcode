import CoreGraphics

/// The transcript as folding needs to see it at one moment: its rows, what the reader has in
/// view or in use, and the settings. `TranscriptFolding` and `CardHolds` decide
/// from this alone.
///
/// The view's arrays are shared, not copied, so don't keep one across a change to the rows:
/// that change would then copy them.
struct FoldContext {
    struct Settings {
        var groupTools = true
        var showThinking = true
        var demoteNotes = false
        var autoExpand: Set<AutoExpand> = []
        var foldsFinishedWork = true
        var foldsSections = true
        var foldsThoughts = true
        /// The Find bar is up, which keeps finished work unfolded.
        var isFinding = false

        /// Dimming progress notes already folds them in with the calls around them, and with
        /// calls or finished work left open the reader has asked to see the work.
        var foldsSectionsNow: Bool {
            foldsSections && foldsFinishedWork && groupTools && !demoteNotes && !isFinding
        }

        /// Whether a step folds away when the next one starts (`EarlierSteps`).
        var foldsStepsNow: Bool {
            foldsThoughts && showThinking && foldsFinishedWork && groupTools && !demoteNotes && !isFinding
        }
    }

    var settings: Settings
    /// Every row there is, folded or not.
    var runs: ToolRuns
    var rawIndexByID: [String: Int]
    /// The rows on display, and where each is laid out.
    var rows: [TranscriptItem]
    var indexByID: [String: Int]
    var entries: [TranscriptLayoutEngine.Entry]
    /// The group or note row standing in for each row folded away.
    var groupIDByRawItemID: [String: String]
    var narrationIDByRawItemID: [String: String]
    /// Settled cards still waiting on their own (`CardHolds`).
    var heldCardIDs: Set<String>
    /// Nil for a transcript in no scroll view.
    var viewport: CGRect?
    /// Where the answer the view stopped at begins, while no more shows above it than the
    /// "Worked for" row takes: finished work above this gives way to that row on screen.
    var heldAnswerTop: () -> CGFloat? = { nil }
    /// The displayed rows the reader's text selection covers.
    var selectedRows: ClosedRange<Int>?
    /// Whether the view follows the end of the transcript.
    var followsBottom: Bool
    /// Whether the reader scrolled up, away from where new rows arrive.
    var isScrolledBack = false
    /// Whether folding a row (by ID) away would pull answer text on screen upward.
    var wouldMoveVisibleAnswer: (String) -> Bool

    /// Whether the reader has the row open or text in it selected.
    func isInUse(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .tool(_, true), .diff(_, true):
            return true
        default:
            break
        }
        guard let selectedRows, let index = indexByID[item.id] else { return false }
        return selectedRows.contains(index)
    }

    func isInUse(rawID: String) -> Bool {
        rawIndexByID[rawID].map { isInUse(runs.rows[$0]) } ?? false
    }
}

/// Runs of calls among all the rows, as `ToolGrouper.memberEnd` groups them.
struct ToolRuns {
    var rows: [TranscriptItem]
    var hidesThinking: Bool
    /// The row each folded one is in (`Projection.groupIDByRawItemID`).
    var owners: [String: String] = [:]

    /// Whether `row` is a thought that isn't drawn among the calls, so it parts none of them:
    /// thinking is off, or it is a title merged into the line above (`ThinkingSteps`).
    func looksPast(_ row: TranscriptItem) -> Bool {
        row.kind == .thinking && (hidesThinking || ThinkingSteps.isMerged(row.id, owners: owners))
    }

    /// Whether the row at `index` is a parent heading nested children (such as a workflow or
    /// sub-agent), looking past hidden thinking.
    func hasNestedChildren(at index: Int) -> Bool {
        let parentDepth = rows[index].depth
        var next = index + 1
        while next < rows.count {
            let candidate = rows[next]
            if looksPast(candidate) {
                next += 1
                continue
            }
            return candidate.depth > parentDepth
        }
        return false
    }

    /// Whether the row at `index` participates in a top-level (`depth == 0`) groupable tool run:
    /// nested children and parents heading nested children split surrounding tool runs rather
    /// than joining them.
    func isTopLevelMember(at index: Int) -> Bool {
        let candidate = rows[index]
        return candidate.depth == 0
            && ToolGrouper.isGroupable(candidate)
            && !hasNestedChildren(at: index)
    }

    /// Whether `lhs` and `rhs` belong to the same contiguous top-level groupable tool run.
    func areInSameRun(_ lhs: Int, _ rhs: Int) -> Bool {
        let lo = min(lhs, rhs), hi = max(lhs, rhs)
        guard lo >= 0, hi < rows.count else { return false }
        return onlyRunMembers(in: lo...hi)
    }

    /// Whether nothing but the rest of its own top-level tool run follows the row at `index`.
    /// Only there can a settled card wait before folding: with anything else (prose, a delegate,
    /// or a workflow with nested children) below it, folding later would pull that up the screen
    /// after the reader has moved on to it.
    func isInTail(_ index: Int) -> Bool {
        onlyRunMembers(in: (index + 1)..<rows.count)
    }

    private func onlyRunMembers(in indices: some Sequence<Int>) -> Bool {
        for index in indices {
            if looksPast(rows[index]) { continue }
            if !isTopLevelMember(at: index) { return false }
        }
        return true
    }
}
