import CoreGraphics
import Foundation

/// Pure geometry and height-anchoring engine for `PCodeTranscriptDocumentView`.
///
/// Owns backing-pixel-rounded item heights, prefix-sum `yOffset`s, `O(log N)` visible-range
/// lookup, tail height ratcheting while streaming, and scroll-origin deltas when an item
/// above the viewport re-measures (eliminating upward-fling jumps).
struct PCodeTranscriptLayoutEngine {
    struct Entry: Equatable {
        let id: String
        var yOffset: CGFloat
        var height: CGFloat
        var spacingAfter: CGFloat
        var isMeasured: Bool
        /// Minimum height ratchet (non-zero while a streaming tail item is open so
        /// paragraph -> heading/table transitions never bounce shorter mid-stream).
        var minHeight: CGFloat
    }

    struct HeightChangeResult: Equatable {
        let oldTotalHeight: CGFloat
        let newTotalHeight: CGFloat
        /// Amount to add to `clipView.bounds.origin.y` to keep visible content stationary
        /// when the resized item is above the viewport and the view is not pinned.
        let scrollOriginDelta: CGFloat

        var didGrow: Bool { newTotalHeight > oldTotalHeight }
        var didShrink: Bool { newTotalHeight < oldTotalHeight }
    }

    private(set) var entries: [Entry] = []
    private(set) var totalHeight: CGFloat = 0
    /// Set whenever an entry may have become unmeasured; the background measurer clears it
    /// once a full scan finds nothing left, so idle passes don't rescan a settled transcript.
    var mayHaveUnmeasured = false
    var topPadding: CGFloat
    var bottomPadding: CGFloat
    var backingScale: CGFloat

    init(topPadding: CGFloat = 16, bottomPadding: CGFloat = 16, backingScale: CGFloat = 2) {
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
        self.backingScale = max(backingScale, 1)
        self.totalHeight = roundToPixel(topPadding + bottomPadding)
    }

    // Keep the gap separate from row spacing: grouping can replace the preceding row.
    private var headerRowID: String?
    private var headerHeight: CGFloat = 0

    private func inset(_ id: String) -> CGFloat { id == headerRowID ? headerHeight : 0 }

    mutating func setAnswerHeader(before index: Int?, height: CGFloat) {
        let id = index.map { entries[$0].id }
        guard id != headerRowID || height != headerHeight else { return }
        if let headerRowID, let old = entries.lastIndex(where: { $0.id == headerRowID }) {
            for i in old..<entries.count { entries[i].yOffset -= headerHeight }
            totalHeight -= headerHeight
        }
        headerRowID = id
        headerHeight = height
        if let index {
            for i in index..<entries.count { entries[i].yOffset += height }
            totalHeight += height
        }
    }

    /// Change the space kept below the last row (the result footer lives there), moving
    /// `totalHeight` with it. No row moves.
    mutating func setBottomPadding(_ padding: CGFloat) {
        let delta = padding - bottomPadding
        guard abs(delta) > 0.0001 else { return }
        bottomPadding = padding
        totalHeight = roundToPixel(max(topPadding + bottomPadding, totalHeight + delta))
    }

    /// Round up to the nearest backing pixel so text baselines never land on fractional pixels.
    func roundToPixel(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        let scale = max(backingScale, 1)
        return ceil(value * scale) / scale
    }

    mutating func reset(items: [(id: String, estimatedHeight: CGFloat, spacingAfter: CGFloat)]) {
        headerRowID = nil
        entries.removeAll(keepingCapacity: true)
        var y = roundToPixel(topPadding)
        for item in items {
            let h = roundToPixel(max(0, item.estimatedHeight))
            let spacing = roundToPixel(max(0, item.spacingAfter))
            entries.append(Entry(
                id: item.id,
                yOffset: y,
                height: h,
                spacingAfter: spacing,
                isMeasured: false,
                minHeight: 0))
            y += h + spacing
        }
        totalHeight = roundToPixel(y + bottomPadding)
        mayHaveUnmeasured = !entries.isEmpty
    }

    @discardableResult
    mutating func append(
        id: String,
        height: CGFloat,
        spacingAfter: CGFloat,
        measured: Bool = true,
        minHeight: CGFloat = 0
    ) -> Int {
        var y: CGFloat
        if let last = entries.last {
            y = last.yOffset + last.height + last.spacingAfter
        } else {
            y = roundToPixel(topPadding)
        }
        y += inset(id)
        let h = roundToPixel(max(0, height))
        let spacing = roundToPixel(max(0, spacingAfter))
        entries.append(Entry(
            id: id,
            yOffset: y,
            height: h,
            spacingAfter: spacing,
            isMeasured: measured,
            minHeight: minHeight))
        if !measured { mayHaveUnmeasured = true }
        totalHeight = roundToPixel(y + h + spacing + bottomPadding)
        return entries.count - 1
    }

    /// Ratchet the minimum height of an active streaming item so it never shrinks until finalized.
    /// Releasing an active ratchet marks the entry unmeasured so the next layout pass settles its true height.
    mutating func setTailRatchet(at index: Int, active: Bool) {
        guard entries.indices.contains(index) else { return }
        if active {
            entries[index].minHeight = entries[index].height
        } else {
            if entries[index].minHeight > 0 {
                entries[index].isMeasured = false
                mayHaveUnmeasured = true
            }
            entries[index].minHeight = 0
        }
    }

    /// Update an entry's `spacingAfter`, shifting trailing `yOffset`s and recomputing `totalHeight`.
    mutating func updateSpacingAfter(at index: Int, spacingAfter: CGFloat) {
        guard entries.indices.contains(index) else { return }
        let newSpacing = roundToPixel(max(0, spacingAfter))
        let delta = newSpacing - entries[index].spacingAfter
        guard abs(delta) > 0.0001 else { return }
        entries[index].spacingAfter = newSpacing
        if index + 1 < entries.count {
            for i in (index + 1)..<entries.count {
                entries[i].yOffset += delta
            }
        }
        totalHeight = roundToPixel(max(topPadding + bottomPadding, totalHeight + delta))
    }

    /// Replace an entry's ID/spacing in place (e.g. when a streaming block changes kind or
    /// a projection reorders surviving rows). When `height` is nil, preserves the slot's
    /// current height until re-measured; pass the surviving item's prior `(height, measured,
    /// minHeight)` to carry measurements across reorders without losing shrink-hold state.
    mutating func replaceEntry(
        at index: Int,
        id: String,
        height: CGFloat? = nil,
        spacingAfter: CGFloat,
        measured: Bool = false,
        minHeight: CGFloat? = nil
    ) {
        guard entries.indices.contains(index) else { return }
        let old = entries[index]
        let newHeight = height.map { roundToPixel(max(0, $0)) } ?? old.height
        let newSpacing = roundToPixel(max(0, spacingAfter))
        let leadingChange = inset(id) - inset(old.id)
        let delta = (newHeight + newSpacing) - (old.height + old.spacingAfter) + leadingChange
        entries[index] = Entry(
            id: id,
            yOffset: old.yOffset + leadingChange,
            height: newHeight,
            spacingAfter: newSpacing,
            isMeasured: measured,
            minHeight: minHeight ?? old.minHeight)
        if !measured {
            mayHaveUnmeasured = true
        }
        if abs(delta) > 0.0001 {
            if index + 1 < entries.count {
                for i in (index + 1)..<entries.count {
                    entries[i].yOffset += delta
                }
            }
            totalHeight = roundToPixel(max(topPadding + bottomPadding, totalHeight + delta))
        }
    }

    /// Insert a new entry at `index`, shifting trailing `yOffset`s and recomputing `totalHeight`.
    @discardableResult
    mutating func insert(
        at index: Int,
        id: String,
        height: CGFloat,
        spacingAfter: CGFloat,
        measured: Bool = true,
        minHeight: CGFloat = 0
    ) -> Int {
        let clampedIndex = min(max(0, index), entries.count)
        if clampedIndex == entries.count {
            return append(
                id: id, height: height, spacingAfter: spacingAfter, measured: measured, minHeight: minHeight)
        }
        let y = entries[clampedIndex].yOffset - inset(entries[clampedIndex].id) + inset(id)
        let h = roundToPixel(max(0, height))
        let spacing = roundToPixel(max(0, spacingAfter))
        let delta = h + spacing + inset(id)
        entries.insert(
            Entry(
                id: id,
                yOffset: y,
                height: h,
                spacingAfter: spacing,
                isMeasured: measured,
                minHeight: minHeight),
            at: clampedIndex)
        if !measured { mayHaveUnmeasured = true }
        for i in (clampedIndex + 1)..<entries.count {
            entries[i].yOffset += delta
        }
        totalHeight = roundToPixel(max(topPadding + bottomPadding, totalHeight + delta))
        return clampedIndex
    }

    /// Remove the entry at `index`, shifting trailing `yOffset`s and recomputing `totalHeight`.
    mutating func remove(at index: Int) {
        guard entries.indices.contains(index) else { return }
        let removed = entries.remove(at: index)
        let delta = removed.height + removed.spacingAfter + inset(removed.id)
        if index < entries.count {
            for i in index..<entries.count {
                entries[i].yOffset -= delta
            }
        }
        if let last = entries.last {
            totalHeight = roundToPixel(last.yOffset + last.height + last.spacingAfter + bottomPadding)
        } else {
            totalHeight = roundToPixel(topPadding + bottomPadding)
        }
    }

    /// Remove all entries from `index..<entries.count` and recompute `totalHeight`.
    mutating func removeTail(from index: Int) {
        guard index >= 0, index < entries.count else { return }
        entries.removeSubrange(index..<entries.count)
        if let last = entries.last {
            totalHeight = roundToPixel(last.yOffset + last.height + last.spacingAfter + bottomPadding)
        } else {
            totalHeight = roundToPixel(topPadding + bottomPadding)
        }
    }

    /// Update an item's height, shift trailing `yOffset`s, and compute the exact scroll-origin
    /// compensation needed to keep visible content stationary when above `viewportTop`.
    mutating func updateHeight(
        at index: Int,
        measuredHeight: CGFloat,
        viewportTop: CGFloat,
        isPinnedToBottom: Bool
    ) -> HeightChangeResult {
        guard entries.indices.contains(index) else {
            return HeightChangeResult(oldTotalHeight: totalHeight, newTotalHeight: totalHeight, scrollOriginDelta: 0)
        }
        let oldTotal = totalHeight
        let oldHeight = entries[index].height
        var newHeight = roundToPixel(max(0, measuredHeight))
        if entries[index].minHeight > 0 {
            newHeight = max(newHeight, entries[index].minHeight)
            entries[index].minHeight = newHeight
        }
        entries[index].isMeasured = true

        let delta = newHeight - oldHeight
        guard abs(delta) > 0.0001 else {
            return HeightChangeResult(oldTotalHeight: oldTotal, newTotalHeight: oldTotal, scrollOriginDelta: 0)
        }

        entries[index].height = newHeight
        if index + 1 < entries.count {
            for i in (index + 1)..<entries.count {
                entries[i].yOffset += delta
            }
        }
        totalHeight = roundToPixel(max(topPadding + bottomPadding, oldTotal + delta))

        // Anchor visible content if the resized item's bottom is at or above the viewport top.
        let itemBottomBefore = entries[index].yOffset + oldHeight
        let scrollDelta: CGFloat
        if !isPinnedToBottom && itemBottomBefore <= viewportTop + 0.5 {
            scrollDelta = delta
        } else {
            scrollDelta = 0
        }
        return HeightChangeResult(
            oldTotalHeight: oldTotal,
            newTotalHeight: totalHeight,
            scrollOriginDelta: scrollDelta)
    }

    /// Mark one entry unmeasured (its content changed while no view was showing it).
    mutating func markUnmeasured(at index: Int) {
        guard entries.indices.contains(index) else { return }
        entries[index].isMeasured = false
        mayHaveUnmeasured = true
    }

    /// Mark all entries unmeasured (e.g. after width or typography change).
    mutating func invalidateAllMeasurements() {
        for i in entries.indices {
            entries[i].isMeasured = false
            entries[i].minHeight = 0
        }
        mayHaveUnmeasured = !entries.isEmpty
    }

    /// `O(log N)` binary search returning the contiguous range of items intersecting `rect`.
    func visibleRange(in rect: CGRect) -> Range<Int> {
        guard !entries.isEmpty, rect.height > 0 else { return 0..<0 }
        let minY = rect.minY
        let maxY = rect.maxY

        // Find first index whose bottom (`yOffset + height`) > `minY`.
        var lo = 0
        var hi = entries.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if entries[mid].yOffset + entries[mid].height <= minY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let start = lo
        guard start < entries.count else { return entries.count..<entries.count }

        // Find first index whose top (`yOffset`) >= `maxY`.
        lo = start
        hi = entries.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if entries[mid].yOffset < maxY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return start..<lo
    }

    /// Index of the item whose vertical band contains `y` (or nearest item for drag clamping).
    func itemIndex(atY y: CGFloat) -> Int? {
        guard !entries.isEmpty else { return nil }
        if y <= entries[0].yOffset { return 0 }
        if y >= entries[entries.count - 1].yOffset { return entries.count - 1 }
        var lo = 0
        var hi = entries.count - 1
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            if entries[mid].yOffset <= y {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }
}

/// Snapshot of a transcript pane's visibility, coverage, and policy-evaluated activity.
struct PCodePaneActivity: Equatable {
    /// Whether the pane should automatically follow the bottom.
    let isActive: Bool
    /// Whether the view and its window are currently visible on screen.
    let isOnScreen: Bool
    /// Whether a covering surface (overlay panel, Peek, modal, or sheet) blocks the pane.
    let isCovered: Bool
}

/// What decides whether a live transcript counts as active (following the bottom) or
/// `pausedAway`. Either way, a hidden transcript or one whose window is off screen is paused.
enum PCodeTranscriptPausePolicy: Equatable {
    /// Active only while its window is key and keyboard focus is in the transcript or its
    /// composer, as in the docked Conductor.
    case focus
    /// A live preview follows output without taking keyboard focus from the main session.
    case peek
    /// The workspace's main session transcript: active whenever its text is on screen, wherever
    /// focus is, so side panels laid out beside it (inspector split, `/btw`, docked Conductor,
    /// Usage card) never stop it following. Paused only while something covers the text: an
    /// overlay or expanded inspector, a floating `/btw` card, an overlay Conductor, Peek,
    /// workspace modal overlays, or a window sheet/app-modal panel.
    case coverage(covered: Bool)

    func evaluate(
        onScreen: Bool,
        isKeyWindow: Bool,
        hasAttachedSheet: Bool,
        focusInPane: Bool
    ) -> PCodePaneActivity {
        let isCovered: Bool
        let isActive: Bool
        switch self {
        case .focus:
            isCovered = hasAttachedSheet
            isActive = onScreen && isKeyWindow && focusInPane && !hasAttachedSheet
        case .peek:
            isCovered = hasAttachedSheet
            isActive = onScreen && !isCovered
        case .coverage(let covered):
            isCovered = covered || hasAttachedSheet
            isActive = onScreen && !isCovered
        }
        return PCodePaneActivity(isActive: isActive, isOnScreen: onScreen, isCovered: isCovered)
    }

    func paneIsActive(onScreen: Bool, isKeyWindow: Bool, hasAttachedSheet: Bool, focusInPane: Bool) -> Bool {
        evaluate(
            onScreen: onScreen,
            isKeyWindow: isKeyWindow,
            hasAttachedSheet: hasAttachedSheet,
            focusInPane: focusInPane
        ).isActive
    }
}

/// Deterministic sticky-bottom state machine for live streaming transcripts.
///
/// Unpins strictly on user intent (live scroll away from bottom, legacy wheel upward,
/// selection drag autoscroll, Find jump, or card expansion) and never writes clip origin
/// while an AppKit live scroll or momentum gesture is active.
///
/// Hysteresis: any upward user scroll that leaves the bottom (`unpinThreshold`) unpins, but
/// re-pinning needs a downward scroll into the wider `bottomThreshold` band. Unpinning only
/// past `bottomThreshold` would let small wheel steps or a short trackpad nudge stay pinned,
/// so the next streamed chunk snapped the reader straight back down.
struct PCodeStickyBottomState: Equatable {
    enum Mode: Equatable {
        case pinnedToBottom
        /// Was `pinnedToBottom`, then the pane lost focus/visibility. Viewport stays frozen
        /// at its last origin while new content appends below the fold.
        case pausedAway
        /// Returned to a `pausedAway` pane that has unread content below the fold. Holds still
        /// briefly so the reader can re-acquire the text before gently resuming auto-scroll.
        case resumingDwell
        case userScrolledUp
    }

    private(set) var mode: Mode = .pinnedToBottom
    private(set) var isLiveScrolling: Bool = false
    /// Whether the current live scroll's most recent movement was upward.
    private var liveScrollLastMovedUpward: Bool = false
    var bottomThreshold: CGFloat = 8
    var unpinThreshold: CGFloat = 1

    /// True only when programmatic bottom-pinning is safe to execute.
    var shouldProgrammaticallyPin: Bool {
        mode == .pinnedToBottom && !isLiveScrolling
    }

    /// True whenever unread content below the fold should surface the "Jump to bottom" cue.
    var showsJumpToBottomWhenUnread: Bool {
        mode != .pinnedToBottom
    }

    /// How far (points) the reader must scroll up from the bottom before "Jump to bottom"
    /// appears without unread content: half a viewport, clamped so short panes still need
    /// a deliberate scroll and tall panes don't need several screens.
    static func scrolledAwayThreshold(viewportHeight: CGFloat) -> CGFloat {
        min(max(viewportHeight * 0.5, 160), 480)
    }

    /// Whether the "Jump to bottom" pill should show. Unread content below the fold shows it
    /// whenever unpinned; otherwise it shows once the user has scrolled meaningfully away.
    /// Paused-away panes only use the unread rule: the reader didn't scroll, the pane just lost
    /// focus. `currentlyVisible` adds hysteresis so it doesn't flicker at the threshold.
    func showsJumpToBottom(
        hasUnread: Bool,
        distanceFromBottom: CGFloat,
        viewportHeight: CGFloat,
        currentlyVisible: Bool,
        hasScrollableOverflow: Bool = true
    ) -> Bool {
        if hasUnread && showsJumpToBottomWhenUnread {
            // In `.pausedAway`, once unread content overflowed below the fold, keep the
            // pill steady across tool collapses/folds until the reader returns or clicks it,
            // as long as the document still has scrollable overflow. When the whole
            // conversation fits inside the viewport, hide the pill immediately.
            // Otherwise (`.userScrolledUp`, `.resumingDwell`), require content below the fold
            // so a transcript that fits on screen never sticks the pill.
            if hasScrollableOverflow && (mode == .pausedAway || distanceFromBottom > unpinThreshold) {
                return true
            }
        }
        guard mode == .userScrolledUp else { return false }
        let threshold = Self.scrolledAwayThreshold(viewportHeight: viewportHeight)
        return distanceFromBottom > (currentlyVisible ? threshold * 0.75 : threshold)
    }

    /// Exact target `clipView.bounds.origin.y` for the bottom of the document,
    /// accounting for `contentInsets` and clip height.
    static func bottomOriginY(
        documentHeight: CGFloat,
        clipHeight: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0
    ) -> CGFloat {
        max(-topInset, documentHeight + bottomInset - clipHeight)
    }

    /// Distance from the current `clipOriginY` to the true bottom (`<= 0` means at/past bottom).
    static func distanceFromBottom(
        clipOriginY: CGFloat,
        documentHeight: CGFloat,
        clipHeight: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0
    ) -> CGFloat {
        let bottom = bottomOriginY(
            documentHeight: documentHeight,
            clipHeight: clipHeight,
            topInset: topInset,
            bottomInset: bottomInset)
        return bottom - clipOriginY
    }

    /// Pane lost focus, switched away, or was hidden/occluded.
    /// Freezes auto-scrolling if following or dwelling; preserves `.userScrolledUp`.
    mutating func didLeavePane() {
        switch mode {
        case .pinnedToBottom, .resumingDwell:
            mode = .pausedAway
        case .pausedAway, .userScrolledUp:
            break
        }
    }

    /// Pane regained focus and visibility. If nothing overflowed below the fold, resumes
    /// `.pinnedToBottom` immediately; otherwise enters `.resumingDwell`.
    @discardableResult
    mutating func didReturnToPane(distanceFromBottom: CGFloat) -> Mode {
        guard mode == .pausedAway else { return mode }
        if distanceFromBottom <= bottomThreshold {
            mode = .pinnedToBottom
        } else {
            mode = .resumingDwell
        }
        return mode
    }

    /// Dwell timer elapsed without user intervention: resume bottom following.
    mutating func didFinishResumingDwell() {
        guard mode == .resumingDwell else { return }
        mode = .pinnedToBottom
    }

    mutating func didStartLiveScroll() {
        isLiveScrolling = true
        liveScrollLastMovedUpward = false
        if mode == .resumingDwell {
            mode = .userScrolledUp
        }
    }

    /// Report an actual live-scroll movement (callers skip no-op bounds notifications).
    mutating func didLiveScroll(distanceFromBottom: CGFloat, movedUpward: Bool) {
        liveScrollLastMovedUpward = movedUpward
        if mode == .resumingDwell {
            mode = .userScrolledUp
        } else if movedUpward && distanceFromBottom > unpinThreshold {
            mode = .userScrolledUp
        }
    }

    /// Re-pins near the bottom unless the gesture's last movement was upward. The reader
    /// scrolling back down is a re-pin even in a paused pane: staying `.pausedAway` there
    /// cleared the pill only for the next row growing below the fold to bring it back.
    mutating func didEndLiveScroll(distanceFromBottom: CGFloat) {
        isLiveScrolling = false
        if distanceFromBottom <= unpinThreshold
            || (distanceFromBottom <= bottomThreshold && !liveScrollLastMovedUpward)
        {
            mode = .pinnedToBottom
        } else if mode == .pinnedToBottom && distanceFromBottom > bottomThreshold {
            mode = .userScrolledUp
        }
        liveScrollLastMovedUpward = false
    }

    /// Legacy mouse wheels do not always fire `willStartLiveScroll`/`didEndLiveScroll`.
    /// Report actual movements only; a no-op bounds change must not re-pin.
    /// Pass `isPaneActive: false` for non-reader bounds changes (such as AppKit clamping
    /// when a window grows) on an inactive pane so they stay `.pausedAway` instead of re-pinning.
    mutating func didLegacyWheelScroll(
        distanceFromBottom: CGFloat,
        movedUpward: Bool,
        isPaneActive: Bool = true
    ) {
        if mode == .resumingDwell {
            if distanceFromBottom <= unpinThreshold
                || (!movedUpward && distanceFromBottom <= bottomThreshold)
            {
                mode = isPaneActive ? .pinnedToBottom : .pausedAway
            } else {
                mode = .userScrolledUp
            }
            return
        }
        if movedUpward && distanceFromBottom > unpinThreshold {
            mode = .userScrolledUp
        } else if distanceFromBottom <= unpinThreshold
            || (!movedUpward && distanceFromBottom <= bottomThreshold)
        {
            // Landing on the bottom re-pins whatever the direction (e.g. AppKit clamping
            // the origin up when the window grows while unpinned near the bottom) when the
            // pane is active or the reader actually wheeled there.
            mode = isPaneActive ? .pinnedToBottom : .pausedAway
        }
    }

    /// Unpin immediately for non-scroll user actions (selection autoscroll, Find jump,
    /// expanding a card while pinned, or clicking during dwell).
    mutating func unpinForUserAction() {
        mode = .userScrolledUp
    }

    /// Re-pin (e.g. clicking "Jump to bottom" or submitting a new prompt). Programmatic
    /// re-pins of an inactive pane pass `isPaneActive: false` and stay `.pausedAway`.
    mutating func pinToBottom(isPaneActive: Bool = true) {
        mode = isPaneActive ? .pinnedToBottom : .pausedAway
    }
}
