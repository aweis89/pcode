import CoreFoundation

/// How long a call's card keeps its running look and then stays on its own row, before it
/// folds into the group above it.
///
/// Decides on values and never reads a clock or starts a timer: the caller passes the time
/// in, and schedules the timers handed back.
struct PCodeCardHolds {
    /// Least time a row keeps its running look (spinner, accent, clock) once it shows it. A
    /// call that settles sooner is still drawn as running until this is up, and only then
    /// as settled, so a read that takes 20ms registers as a beat of work instead of a
    /// one-frame flash of colour. Each row times itself from its own start, so a burst
    /// settles as a quick cascade and the transcript never trails the turn by more than this.
    ///
    /// The gate is `upsertItem`, which every live row passes through, so top-level cards,
    /// nested calls and the rows of an expanded group all get it without knowing about it.
    /// It applies to live updates of a transcript on screen: replayed history, and a
    /// document in no window, settle at once. Prose arriving below cuts it short too: a row
    /// settling (and folding) above an answer already on screen would pull the answer up.
    var minimumRunningLookSeconds: CFTimeInterval = 0.6
    /// The longest a settled card waits on its own before folding into its group, and (up to
    /// `foldQuietSeconds`) how long the run must go quiet first. `0` folds at once.
    ///
    /// Cards fold as a batch, in one motion: each settle pushes the fold back to
    /// `foldQuietSeconds` after it, but never past this long after the batch's first card,
    /// so a steady stream of calls keeps folding rather than piling up.
    /// A card that settled less than `foldQuietSeconds` before that deadline sits it out and
    /// starts the next batch.
    ///
    /// Both are short: a call registers through `minimumRunningLookSeconds`, and this wait only
    /// gathers calls finishing together into one motion.
    var minimumLiveCardSeconds: CFTimeInterval = 0.6
    /// How long after its last call settles a run waits before its settled cards fold, and
    /// the least time any one card stays up (unless other rows land below its run, or the
    /// turn ends).
    var foldQuietSeconds: CFTimeInterval = 0.3
    /// How often to check whether cards kept from folding (open, selected or above visible
    /// answer text) can fold yet. It repeats while any is kept, so it is slower than a fold.
    var heldCardRecheckSeconds: CFTimeInterval = 2
    private var cardQuietSeconds: CFTimeInterval { min(minimumLiveCardSeconds, foldQuietSeconds) }

    /// Ends one row's running look, if it is still current when it fires.
    struct LookTimer {
        let id: String
        let delay: CFTimeInterval
        fileprivate let token: UInt64
    }

    /// Folds the waiting cards, if it is still current when it fires.
    struct FoldTimer {
        let delay: CFTimeInterval
        fileprivate let token: UInt64
    }

    private struct DeferredSettle {
        var item: PCodeTranscriptItem
        let token: UInt64
    }

    /// When each live tool/diff row started showing as active, so its running look can be
    /// held for `minimumRunningLookSeconds`.
    private var activeSinceByID: [String: CFTimeInterval] = [:]
    /// Settled rows still drawn as running, with the row each becomes once its time is up.
    private var deferredSettles: [String: DeferredSettle] = [:]
    private var nextLookToken: UInt64 = 0
    /// Settled cards still shown on their own below their group, waiting to fold into it
    /// together (`hold`), and when each settled.
    private var heldSince: [String: CFTimeInterval] = [:]
    /// When the first card of the waiting batch was held, which bounds how long it waits.
    private var batchStartedAt: CFTimeInterval?
    /// The one fold timer still standing; arming another retires it.
    private var foldToken: UInt64?
    private var nextFoldToken: UInt64 = 0

    // MARK: A row's running look

    /// The row started running (again): it no longer waits to fold.
    mutating func started(_ id: String, at now: CFTimeInterval) {
        activeSinceByID[id] = now
        release(id)
    }

    /// The row is drawn as settled from now on.
    mutating func stoppedRunning(_ id: String) {
        activeSinceByID.removeValue(forKey: id)
    }

    enum SettleTiming {
        case applyNow
        /// Kept for the look timer already running.
        case keptWaiting
        case startedWaiting(LookTimer)
    }

    /// Hold back a settle that would cut a row's running look short of
    /// `minimumRunningLookSeconds`. `isLive` is false for replayed rows and for a view in no
    /// window.
    mutating func deferSettle(
        _ item: PCodeTranscriptItem, isLive: Bool, isDrawnRunning: Bool, at now: CFTimeInterval
    ) -> SettleTiming {
        let canDefer = isLive && !PCodeToolGrouper.isActive(item) && minimumRunningLookSeconds > 0
        if var waiting = deferredSettles[item.id] {
            if !canDefer {
                // Running again, non-live settle (`reveal: false`), detached view, or hold disabled:
                // drop the deferred entry and apply `item` immediately.
                deferredSettles.removeValue(forKey: item.id)
                return .applyNow
            }
            // More about the same settled call (its summary after its diff): the newest wins,
            // on the timer already running.
            waiting.item = item
            deferredSettles[item.id] = waiting
            return .keptWaiting
        }
        guard canDefer, isDrawnRunning, let shownSince = activeSinceByID[item.id] else { return .applyNow }
        let remaining = minimumRunningLookSeconds - (now - shownSince)
        guard remaining > 0 else { return .applyNow }
        nextLookToken &+= 1
        deferredSettles[item.id] = DeferredSettle(item: item, token: nextLookToken)
        return .startedWaiting(LookTimer(id: item.id, delay: remaining, token: nextLookToken))
    }

    func isCurrent(_ timer: LookTimer) -> Bool { deferredSettles[timer.id]?.token == timer.token }

    /// The rows still held in their running look.
    var deferredIDs: some Collection<String> { deferredSettles.keys }

    /// Stop holding a settle back, returning the row to show in place of `drawn` (nil if that
    /// is gone).
    mutating func takeDeferredSettle(
        _ id: String, replacing drawn: PCodeTranscriptItem?
    ) -> PCodeTranscriptItem? {
        guard let waiting = deferredSettles.removeValue(forKey: id), let drawn else { return nil }
        return Self.carryingExpansion(from: drawn, to: waiting.item)
    }

    /// `settled` as it should open now: the reader may have expanded or collapsed the row
    /// since the settle was held back.
    private static func carryingExpansion(
        from current: PCodeTranscriptItem,
        to settled: PCodeTranscriptItem
    ) -> PCodeTranscriptItem {
        let isExpandedNow: Bool
        switch current.payload {
        case .tool(_, let isExpanded), .diff(_, let isExpanded): isExpandedNow = isExpanded
        default: return settled
        }
        switch settled.payload {
        case .tool(let call, let wasExpanded):
            let expanded = isExpandedNow && (call.canExpand || call.isDelegate)
            return expanded == wasExpanded ? settled : settled.withPayload(.tool(call, isExpanded: expanded))
        case .diff(let diff, let wasExpanded):
            return isExpandedNow == wasExpanded ? settled : settled.withPayload(.diff(diff, isExpanded: isExpandedNow))
        default:
            return settled
        }
    }

    // MARK: A settled card's wait

    var heldIDs: Set<String> { Set(heldSince.keys) }

    func isHeld(_ id: String) -> Bool { heldSince[id] != nil }

    /// The card no longer waits to fold.
    mutating func release(_ id: String) {
        heldSince.removeValue(forKey: id)
        if heldSince.isEmpty {
            batchStartedAt = nil
            foldToken = nil
        }
    }

    struct Settlement {
        /// Whether the card folds now rather than waiting.
        var foldsNow = false
        /// Waiting cards folding in the same motion (with this one, if it folds), in
        /// transcript order.
        var batchIDs: [String] = []
        var timer: FoldTimer?
    }

    /// Decide whether the card at `rawIndex`, which just settled, folds now, and which waiting
    /// cards fold with it.
    ///
    /// Keep settled cards readable below a collapsed group pill, then fold them as a
    /// batch (`hold`). That only works at the tail: a card with later rows under
    /// it folds once its run's deferred settles finish (unless the reader is in it),
    /// so those rows move once and at once.
    /// When the group is already expanded, the row stays in place at the same depth so
    /// it settles immediately with no hold, ghost, or pulse; don't ask then.
    mutating func settled(
        _ id: String, rawIndex: Int, at now: CFTimeInterval, in context: PCodeFoldContext
    ) -> Settlement {
        if context.runs.isInTail(rawIndex) {
            return Settlement(timer: hold(id, at: now))
        }
        let inUse = context.isInUse(context.runs.rows[rawIndex])
        if hasDeferredSibling(ofRowAt: rawIndex, in: context) {
            // Sibling cards in this run are still finishing their running look: hold
            // briefly so the whole run folds above the prose in one motion.
            if inUse { return Settlement(timer: hold(id, at: now)) }
            heldSince[id] = now
            return Settlement(timer: foldToken == nil ? armFold(after: max(0.05, minimumRunningLookSeconds)) : nil)
        }
        // No more deferred siblings in this non-tail run: fold any waiting non-in-use
        // siblings immediately (even if this card itself is `inUse` and stays open).
        var settlement = Settlement()
        for heldID in heldIDs {
            guard let heldIndex = context.rawIndexByID[heldID],
                  context.runs.areInSameRun(rawIndex, heldIndex),
                  !context.isInUse(context.runs.rows[heldIndex]),
                  !context.wouldMoveVisibleAnswer(heldID)
            else { continue }
            release(heldID)
            settlement.batchIDs.append(heldID)
        }
        // Folding above answer text on screen would pull it up: wait, as
        // `takeFoldable` does, until it has scrolled out of view.
        settlement.foldsNow = !inUse && !context.wouldMoveVisibleAnswer(id)
        if !settlement.foldsNow {
            settlement.timer = hold(id, at: now)
        } else if !settlement.batchIDs.isEmpty {
            settlement.batchIDs.append(id)
        }
        Self.sort(&settlement.batchIDs, in: context)
        return settlement
    }

    /// Whether another top-level card in the same tool run is still waiting out its
    /// `minimumRunningLookSeconds` (so a non-tail batch can fold together once the last
    /// sibling settles).
    private func hasDeferredSibling(ofRowAt rawIndex: Int, in context: PCodeFoldContext) -> Bool {
        deferredSettles.keys.contains { id in
            guard let index = context.rawIndexByID[id], index != rawIndex else { return false }
            return context.runs.isTopLevelMember(at: index) && context.runs.areInSameRun(rawIndex, index)
        }
    }

    /// Keep a just-settled card on its own below its group, to fold with the rest of its
    /// batch: `foldQuietSeconds` after the run's latest settle, and no later than
    /// `minimumLiveCardSeconds` after the batch's first.
    private mutating func hold(_ id: String, at now: CFTimeInterval) -> FoldTimer {
        heldSince[id] = now
        let batchStart = batchStartedAt ?? now
        batchStartedAt = batchStart
        let deadline = min(now + cardQuietSeconds, batchStart + minimumLiveCardSeconds)
        return armFold(after: max(0, deadline - now))
    }

    // MARK: Folding the waiting cards

    private mutating func armFold(after delay: CFTimeInterval) -> FoldTimer {
        nextFoldToken &+= 1
        foldToken = nextFoldToken
        return FoldTimer(delay: delay, token: nextFoldToken)
    }

    func isCurrent(_ timer: FoldTimer) -> Bool { foldToken == timer.token }

    /// Retire the fold timer; the cards keep waiting.
    mutating func cancelFoldTimer() { foldToken = nil }

    /// The timer cards left waiting without one need, if any.
    mutating func resumeFoldTimer() -> FoldTimer? {
        guard !heldSince.isEmpty, foldToken == nil, minimumLiveCardSeconds > 0 else { return nil }
        return armFold(after: max(0.05, cardQuietSeconds))
    }

    /// Start folding the waiting cards, retiring their timer. False when none waits; otherwise
    /// bring the rows up to date and `takeFoldable`.
    mutating func beginFold() -> Bool {
        foldToken = nil
        guard !heldSince.isEmpty else {
            batchStartedAt = nil
            return false
        }
        return true
    }

    /// Stop holding the cards that may fold now, returning them in transcript order with the
    /// timer for the rest. A card the reader has expanded or
    /// selected text in stays, and is looked at again later, rather than vanishing into the
    /// pill under them. With `sparingRecent` (the batch's fold timer ran out), so does one
    /// that settled too recently to have been read. A card `isInOpenGroup` (by raw index)
    /// already shows where it belongs, so it is let go without folding.
    mutating func takeFoldable(
        sparingRecent: Bool, at now: CFTimeInterval, in context: PCodeFoldContext, isInOpenGroup: (Int) -> Bool
    ) -> (ids: [String], timer: FoldTimer?) {
        guard context.settings.groupTools else {
            releaseAll()
            return ([], nil)
        }
        var foldingIDs: [String] = []
        var sparedSince: [CFTimeInterval] = []
        for (id, since) in heldSince {
            if let rawIndex = context.rawIndexByID[id], context.runs.rows.indices.contains(rawIndex) {
                if isInOpenGroup(rawIndex) {
                    heldSince.removeValue(forKey: id)
                    continue
                }
                if context.isInUse(context.runs.rows[rawIndex]) { continue }
                // Folding rows away above answer text on screen would pull it up; the card
                // waits, and folds on a later check once it has scrolled out of view.
                if context.wouldMoveVisibleAnswer(id) { continue }
                // Cards settling within a frame or two of each other still fold together. Off
                // the tail, waiting would only pull up more of what follows.
                if sparingRecent, now - since < cardQuietSeconds - 0.05, context.runs.isInTail(rawIndex) {
                    sparedSince.append(since)
                    continue
                }
            }
            heldSince.removeValue(forKey: id)
            foldingIDs.append(id)
        }
        Self.sort(&foldingIDs, in: context)
        var timer: FoldTimer?
        if heldSince.isEmpty {
            batchStartedAt = nil
        } else if let oldest = sparedSince.min(), let newest = sparedSince.max() {
            // The spared cards are the next batch, on the same terms as any other.
            batchStartedAt = oldest
            let deadline = min(newest + cardQuietSeconds, oldest + minimumLiveCardSeconds)
            timer = armFold(after: max(0.05, deadline - now))
        } else if minimumLiveCardSeconds > 0 {
            // Only cards in use are left: checked again in a while. The next call to settle
            // starts a batch of its own.
            batchStartedAt = nil
            timer = armFold(after: heldCardRecheckSeconds)
        } else {
            releaseAll()
        }
        return (foldingIDs, timer)
    }

    private mutating func releaseAll() {
        heldSince.removeAll(keepingCapacity: false)
        batchStartedAt = nil
    }

    private static func sort(_ ids: inout [String], in context: PCodeFoldContext) {
        ids.sort { (context.rawIndexByID[$0] ?? Int.max) < (context.rawIndexByID[$1] ?? Int.max) }
    }

    // MARK: Rows changing under it

    /// The row is gone.
    mutating func forget(_ id: String) {
        stoppedRunning(id)
        release(id)
        deferredSettles.removeValue(forKey: id)
    }

    /// How long the row has shown as running, to `resumeRunning` under another ID.
    func runningSince(_ id: String) -> CFTimeInterval? { activeSinceByID[id] }

    /// The running row takes over a look that began earlier, under another ID.
    mutating func resumeRunning(_ id: String, since: CFTimeInterval) { activeSinceByID[id] = since }

    /// Start over with a transcript that shows `items`. Timers handed out before find nothing
    /// current.
    mutating func reset(showing items: [PCodeTranscriptItem], at now: CFTimeInterval) {
        activeSinceByID.removeAll(keepingCapacity: false)
        deferredSettles.removeAll(keepingCapacity: false)
        releaseAll()
        foldToken = nil
        for item in items where PCodeToolGrouper.isActive(item) { activeSinceByID[item.id] = now }
    }
}
