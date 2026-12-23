import CoreGraphics

/// The places in a transcript the reader can be taken to: the turns, the "New" divider, where
/// they were reading before, and a jump still waiting for the transcript to have a size.
///
/// Says where a jump should land. The transcript says where rows are, scrolls there, and
/// draws the divider.
final class PCodeTranscriptPlaces {
    typealias Item = PCodeTranscriptItem

    // MARK: Turns

    /// Where the prompts carrying a turn ID are, in order, for O(turns) scroll-spy.
    private var turns: [(index: Int, id: String)] = []
    /// The turn last reported as the one being read.
    private(set) var shownTurnID: String?

    func turnsCleared() { turns.removeAll(keepingCapacity: true) }

    func noteTurn(_ id: String, at index: Int) { turns.append((index, id)) }

    func row(ofTurn id: String) -> Int? { turns.first { $0.id == id }?.index }

    /// The turn that owns the viewport: the last one starting at or above `probeY`.
    /// `isAtBottom` always means the final turn, even if it is short.
    func turn(isAtBottom: Bool, probeY: CGFloat, rowTop: (Int) -> CGFloat?) -> String? {
        if isAtBottom { return turns.last?.id }
        var candidate: String?
        for turn in turns {
            guard let top = rowTop(turn.index) else { continue }
            guard top <= probeY else { break }
            candidate = turn.id
        }
        return candidate ?? turns.first?.id
    }

    /// Note that `id` is being read now. False when that was already reported.
    func show(turn id: String?) -> Bool {
        guard id != shownTurnID else { return false }
        shownTurnID = id
        return true
    }

    /// Report the turn again, even if it is the same one.
    func forgetShownTurn() { shownTurnID = nil }

    // MARK: The "New" divider

    /// What the user had seen when this session was opened unread.
    private var seen: PCodeNewDivider.Position?
    /// The first new raw row, resolved from `seen` for the rows loaded now.
    private(set) var firstNewRowID: String?
    /// Whether opening the session should bring what is new into view, and whether it still has to.
    private var wantsNewInView = false
    private(set) var isNewLandingPending = false
    private var prefersAnswer = false
    private var previous: PCodeTranscriptPosition?

    static func isMainPrompt(_ item: Item) -> Bool {
        if case .prompt(_, _, let isSide) = item.payload { return !isSide }
        return false
    }

    /// The session was opened having `seen` this much; nil shows no divider.
    func opened(
        seen position: PCodeNewDivider.Position?, scroll: Bool, preferAnswer: Bool, previous: PCodeTranscriptPosition?
    ) {
        prefersAnswer = preferAnswer
        self.previous = previous
        seen = position
        wantsNewInView = scroll && (position != nil || preferAnswer)
        isNewLandingPending = wantsNewInView
    }

    /// Find the first new row among the rows now loaded. `rescroll` lands on it again after
    /// something else (a host's history redraw) moved to the bottom.
    func rowsLoaded(_ rawItems: [Item], rescroll: Bool) {
        if rescroll, wantsNewInView { isNewLandingPending = true }
        firstNewRowID = nil
        if let seen, let index = PCodeNewDivider.firstNewIndex(isPrompt: rawItems.map(Self.isMainPrompt), seen: seen) {
            firstNewRowID = rawItems[index].id
        }
    }

    /// The reader scrolled, or an explicit jump outranks the one-shot landing still waiting.
    func dropNewLanding() {
        isNewLandingPending = false
        wantsNewInView = false
    }

    enum NewLanding {
        case answer(messageID: String, index: Int)
        case divider
    }

    /// Where opening the session lands, once: the unread answer if that was asked for and it
    /// is new, else the divider if what is new does not fit below it. Nil leaves the view where
    /// it is, still waiting if the divider has no place yet.
    func takeNewLanding(
        answer: () -> (messageID: String, index: Int)?, dividerRow: Int?, dividerY: CGFloat?,
        contentHeight: CGFloat, viewportHeight: CGFloat
    ) -> NewLanding? {
        guard isNewLandingPending else { return nil }
        if prefersAnswer, let answer = answer(), answer.index >= (dividerRow ?? 0) {
            isNewLandingPending = false
            return .answer(messageID: answer.messageID, index: answer.index)
        }
        guard let dividerY else { return nil }
        isNewLandingPending = false
        return PCodeNewDivider.shouldScrollToDivider(
            dividerY: dividerY, contentHeight: contentHeight, viewportHeight: viewportHeight) ? .divider : nil
    }

    /// The scroll origin that shows the divider at the top.
    static func top(ofDividerAt y: CGFloat) -> CGFloat { y - 14 }

    /// Where the reader was before, or the divider: a cold reopen may only have the
    /// persisted prompt boundary, not a live viewport.
    func previousTop(dividerY: CGFloat?, rowTop: (Int) -> CGFloat?) -> CGFloat? {
        if case .turn(let id, let offset) = previous, let row = row(ofTurn: id), let top = rowTop(row) {
            return top + offset
        }
        return dividerY.map(Self.top)
    }

    // MARK: Jumps waiting for a size

    /// The latest answer is to be brought into view.
    private(set) var isAnswerLandingPending = false
    /// The row holding a search match, to be brought into view.
    private var pendingMatchRowID: String?

    func awaitAnswer() { isAnswerLandingPending = true }

    func dropAnswerLanding() { isAnswerLandingPending = false }

    func awaitMatch(inRow id: String) { pendingMatchRowID = id }

    /// The row to scroll to for a search match, once.
    func takeMatchRow() -> String? {
        defer { pendingMatchRowID = nil }
        return pendingMatchRowID
    }

    /// The reader scrolled somewhere of their own.
    func dropPendingJumps() {
        pendingMatchRowID = nil
        isAnswerLandingPending = false
    }
}
