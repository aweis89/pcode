import AppKit

/// Which thoughts are folded, and when one folds on its own (`ThinkingCardView.Look`).
extension TranscriptDocumentView {
    /// Update `showThinking`, optionally without row-shift animation (used when
    /// syncing a newly attached transcript to its host's mode).
    func setShowThinking(_ shown: Bool, animate: Bool) {
        flushPendingProjection()
        guard shown != showThinking else { return }
        let previous = animateShowThinkingChanges
        animateShowThinkingChanges = animate
        defer { animateShowThinkingChanges = previous }
        showThinking = shown
    }

    /// Show thinking as `display`. Folding goes first, so that moving between hidden and every
    /// thought doesn't pass through auto-collapse. Hidden thoughts keep the setting's folding.
    func setThinking(_ display: ThinkingDisplay) {
        switch display {
        case .shown: foldsThoughts = false
        case .autoCollapsed: foldsThoughts = true
        case .hidden: break
        }
        showThinking = display != .hidden
    }

    func noteThinkingChange(from old: ThinkingDisplay) {
        if old != .shown { thinkingBeforeShown = old }
    }

    /// Finished work holds the turn's thoughts, so it stays open while every thought shows.
    var foldsFinishedWorkNow: Bool {
        let showsEveryThought = showThinking && !foldsThoughts
        return foldsFinishedWork && !showsEveryThought
    }

    /// Resume against the old layout, before the delta changes its line lengths. A title
    /// can become a paragraph, and a settled thought can fold or continue under the same ID.
    func prepareThoughtReveal(_ item: TranscriptItem, reveal: Bool) {
        let style = reveals.state(of: item.id)?.style
        guard reveal, showThinking, reveals.typesThought(item) else {
            if style == .inkSweep { reveals.forget(item.id) }
            return
        }
        if style == .curtain { reveals.forget(item.id) }
        resumeDraftRevealIfNeeded(for: item)
        reveals.textPaused(item.id, false)
        scheduleTextPause(thoughtID: item.id)
    }

    func thoughtLook(of item: TranscriptItem) -> ThinkingCardView.Look {
        guard case .thinking(let thinking) = item.payload, thinking.caption == nil else { return .open }
        if thinking.isStreaming || item.id == awakeThoughtID { return .live }
        return foldsThoughts != folding.toggledThoughtIDs.contains(item.id) ? .folded : .open
    }

    /// The thought that led to the calls running at the end, in rows that just loaded.
    func thoughtOverRunningCalls() -> String? {
        var hasRunningCall = false
        for item in rawItems.reversed() {
            if case .thinking(let thought) = item.payload, item.depth == 0 {
                return hasRunningCall && thought.caption == nil ? item.id : nil
            }
            guard item.depth > 0 || !Self.movesOnFromThought(item) else { return nil }
            if ToolGrouper.isActive(item) { hasRunningCall = true }
        }
        return nil
    }

    func toggleThought(id: String) {
        guard let index = itemIndexByID[id] else { return }
        let look = thoughtLook(of: items[index])
        guard !items[index].isStreamingThought, (mountedViews[id] as? ThinkingCardView)?.isExpandable != false else { return }
        if look == .folded { unpinFromBottom() }
        // A settled thought can be put away before its calls finish.
        if awakeThoughtID == id { awakeThoughtID = nil }
        let wantsFold = look != .folded
        let needsOverride = wantsFold != foldsThoughts
        if needsOverride != folding.toggledThoughtIDs.contains(id) { folding.toggleThought(id) }
        layoutEngine.setTailRatchet(at: index, active: false)
        shrinkHolds.readerResized(id)
        relayThought(at: index)
    }

    /// Whether `item`, arriving at the end, moves on from the thought before it. The calls that
    /// thought led to don't: it stays open over them, to say what they are for.
    static func movesOnFromThought(_ item: TranscriptItem) -> Bool {
        if case .note = item.payload { return false }
        return item.depth == 0 && !Narration.isToolLike(item)
    }

    /// The model is about to move on from the last thought and its calls, so the thought takes
    /// the look it keeps. Before what follows lands: folding later would pull that up the
    /// screen. `redraws` is false when its step is about to fold away (`EarlierSteps`).
    /// Returns the thought.
    @discardableResult
    func restAwakeThought(redraws: Bool = true) -> String? {
        // A note can land in the middle of one; it rests once it has settled.
        guard let id = awakeThoughtID, indexOfRawItem(id: id).map({ rawItems[$0].isStreamingThought }) != true
        else { return nil }
        awakeThoughtID = nil
        guard !isReloadingHistory, let index = itemIndexByID[id] else { return nil }
        // Not while the reader has text in it selected, or scrolled back to read it.
        let isScrolledBackTo = following.mode == .userScrolledUp && !following.isHoldingAnswer && isRevealRowInView(id)
        if foldsThoughts, !folding.toggledThoughtIDs.contains(id), foldContext.isInUse(items[index]) || isScrolledBackTo {
            folding.toggleThought(id, byReader: false)
        }
        if redraws { relayRestedThought(at: index) }
        return id
    }

    func relayRestedThought(at index: Int) {
        layoutEngine.setTailRatchet(at: index, active: false)
        // Folded with its top above the viewport, it would leave a following reader on blank
        // space, with what comes next landing out of sight above.
        if following.followsBottom, let scrollView = enclosingScrollView,
           layoutEngine.entries[index].yOffset < scrollView.contentView.bounds.minY + scrollView.contentInsets.top {
            settlingAtTrueBottom { relayThought(at: index) }
        } else {
            relayThought(at: index)
        }
    }

    /// Draw the thought at `index` in its current look.
    private func relayThought(at index: Int) {
        let id = items[index].id
        find.contentWillChange()
        removeAttributedCache(for: id)
        appliedStates.removeValue(forKey: id)
        if mountedViews[id] == nil { layoutEngine.markUnmeasured(at: index) }
        find.contentDidChange()
        mountViews(in: pcodeClipViewportRect)
        guard let proxy = accessibilityRowProxies[id] else { return }
        proxy.setAccessibilityLabel(accessibilityMetadata(for: items[index]).label)
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    /// The setting changed: every thought follows it again, whatever the reader did to it.
    func relayThoughts() {
        folding.forgetToggledThoughts()
        find.contentWillChange()
        for (index, item) in items.enumerated() where item.kind == .thinking {
            shrinkHolds.readerResized(item.id)
            removeAttributedCache(for: item.id)
            appliedStates.removeValue(forKey: item.id)
            layoutEngine.markUnmeasured(at: index)
        }
        find.contentDidChange()
        mountViews(in: pcodeClipViewportRect)
    }
}
