import AppKit

/// Where the live heading (`LiveHeading`) stands in the transcript, and how it moves.
extension TranscriptDocumentView {
    /// A turn started or ended. `makeView` builds the heading's view, one for the whole turn.
    func setTurnLive(_ live: Bool, makeView: (LiveHeadingModel) -> NSView) {
        guard isTurnLive != live else { return }
        if live { endEditFoldForLiveTurn() }
        isTurnLive = live
        textFlow.stop()
        if live {
            liveHeadingView?.removeFromSuperview()
            let view = makeView(liveHeading)
            view.wantsLayer = true
            view.layer?.zPosition = 1
            addSubview(view)
            liveHeadingView = view
        }
        // A result can finish measuring before the turn change reaches us, or vice versa.
        // Keep measuring it, but only show and reserve space for it once the turn is over.
        resultFooterView?.isHidden = live || hidesRowsBelowEdit
        if !live && resultFooterHeight > 0 { following.resultArrived() } else { following.resultLeft() }
        refreshLiveHeading()
        updateFooterLayout()
    }

    var showsLiveHeading: Bool { isTurnLive && !textFlow.isFlowing && !agentsCarryTurn }

    func setAgentsCarryTurn(_ carry: Bool) {
        guard agentsCarryTurn != carry else { return }
        agentsCarryTurn = carry
        refreshLiveHeading()
    }

    func textArrived() {
        if isTurnLive, !isReloadingHistory { textFlow.arrived() }
    }

    /// Project again if the heading is where it no longer belongs.
    func refreshLiveHeading() {
        flushPendingProjection()
        guard (liveHeadingID != nil) != showsLiveHeading else { return }
        reprojectForLiveHeading()
    }

    func placeLiveHeading(in rows: inout [TranscriptItem]) {
        let previous = liveHeadingID
        liveHeadingID = showsLiveHeading ? LiveHeading.place(in: &rows, folds: groupTools) : nil
        if let previous, previous != liveHeadingID { shrinkHolds.headingLeft(previous) }
        firstLiveWorkID = LiveHeading.firstWorkID(under: liveHeadingID, in: rows)
    }

    /// Bring the heading's view in line with the row it stands on.
    func updateLiveHeading() {
        guard let view = liveHeadingView else { return }
        defer { liveHeading.onPlaced?() }
        guard let id = liveHeadingID, let index = itemIndexByID[id], layoutEngine.entries.indices.contains(index),
              case .toolGroup(let group) = items[index].payload
        else {
            lagLiveHeading(under: nil, by: 0)
            return liveHeading.show(nil)
        }
        liveHeading.restyle(.init(typography: typography, theme: theme))
        // The thought over it says what is happening, so the line under the spinner is empty.
        let isUnderThought = index > 0 && items[index - 1].isStreamingThought
        liveHeading.show(.init(
            showsPhase: !isUnderThought,
            summary: group.plainSummaryText, canExpand: !group.entries.isEmpty, isExpanded: group.isExpanded,
            hasRunningCall: LiveHeading.hasRunningCall(in: items)))
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let column = columnMetrics(forAvailableWidth: availableWidth)
        let span = rowHorizontalSpan(for: items[index], column: column, availableWidth: availableWidth)
        lagLiveHeading(
            under: index > 0 ? mountedViews[items[index - 1].id] as? ThinkingCardView : nil,
            by: min(following.glideDistance, isUnderThought ? .greatestFiniteMagnitude : liveHeadingLag))
        let frame = CGRect(
            x: span.x, y: layoutEngine.entries[index].yOffset - liveHeadingLag, width: span.width,
            height: LiveHeading.height)
        if view.frame != frame { view.frame = frame }
    }

    /// Draw the heading `lag` above its row, or as much as `thought` over it can hide of its end.
    func lagLiveHeading(under thought: ThinkingCardView?, by lag: CGFloat) {
        if concealedThought !== thought { concealedThought?.concealTail(0) }
        thought?.concealTail(lag)
        concealedThought = thought
        liveHeadingLag = thought?.concealedTail ?? 0
    }

    /// Where the heading is drawn on screen, if there is one.
    func captureLiveHeadingStart() -> CGFloat? {
        guard liveHeadingID != nil, window != nil, !Motion.appKitReduceMotion, let view = liveHeadingView
        else { return nil }
        return view.frame.minY + Self.inFlightShift(of: view) - (enclosingScrollView?.contentView.bounds.minY ?? 0)
    }

    /// Move the heading from where it was to the row it stands on now, with the rows around it.
    func glideLiveHeading(from start: CGFloat, _ motion: Motion.Glide) {
        guard liveHeadingID != nil, let view = liveHeadingView else { return }
        let shift = start - (view.frame.minY - (enclosingScrollView?.contentView.bounds.minY ?? 0))
        view.layer?.glideRow(
            from: shift, limit: max(400, enclosingScrollView?.contentView.bounds.height ?? 400), motion)
    }
}
