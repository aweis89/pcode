import AppKit

/// Which thoughts are folded, and when one folds on its own (`ThinkingCardView.Look`).
extension TranscriptDocumentView {
    func thoughtLook(of item: TranscriptItem) -> ThinkingCardView.Look {
        guard case .thinking(let thinking) = item.payload, thinking.caption == nil else { return .open }
        if thinking.isStreaming || item.id == awakeThoughtID { return .live }
        return foldsThoughts != folding.toggledThoughtIDs.contains(item.id) ? .folded : .open
    }

    func toggleThought(id: String) {
        guard let index = itemIndexByID[id] else { return }
        let look = thoughtLook(of: items[index])
        guard look != .live, (mountedViews[id] as? ThinkingCardView)?.isExpandable != false else { return }
        if look == .folded { unpinFromBottom() }
        folding.toggleThought(id)
        shrinkHolds.readerResized(id)
        relayThought(at: index)
    }

    /// Something is about to follow the last thought, so it takes the look it keeps. Not when
    /// it settles: the model may well go on thinking, and the reader finishes the last lines.
    /// But before what follows lands: folding later would pull that up the screen.
    func restAwakeThought() {
        // A note can land in the middle of one; it rests once it has settled.
        guard let id = awakeThoughtID, indexOfRawItem(id: id).map({ rawItems[$0].isStreamingThought }) != true
        else { return }
        awakeThoughtID = nil
        guard !isReloadingHistory, let index = itemIndexByID[id] else { return }
        // Not while the reader has text in it selected, or scrolled back to read it.
        let isScrolledBackTo = following.mode == .userScrolledUp && !following.isHoldingAnswer && isRevealRowInView(id)
        if foldsThoughts, !folding.toggledThoughtIDs.contains(id), foldContext.isInUse(items[index]) || isScrolledBackTo {
            folding.toggleThought(id)
        }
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
