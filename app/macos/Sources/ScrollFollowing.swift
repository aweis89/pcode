import AppKit

/// The part of the transcript in the window: where it is scrolled to, and what covers its edges.
struct TranscriptViewport: Equatable {
    var originY: CGFloat
    var height: CGFloat
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0

    /// What nothing covers: the composer dock and the steering bubbles are in `bottomInset`.
    var unobstructedHeight: CGFloat { max(0, height - topInset - bottomInset) }

    /// The document position at the lower edge of what nothing covers.
    var visibleBottom: CGFloat { originY + height - bottomInset }

    /// The scroll origin that shows the end of a document this tall.
    func bottomOriginY(documentHeight: CGFloat) -> CGFloat {
        StickyBottomState.bottomOriginY(
            documentHeight: documentHeight, clipHeight: height, topInset: topInset, bottomInset: bottomInset)
    }

    /// How far the end of a document this tall is below the viewport (`<= 0` at or past it).
    func distanceFromBottom(documentHeight: CGFloat) -> CGFloat {
        bottomOriginY(documentHeight: documentHeight) - originY
    }
}

extension TranscriptViewport {
    init(_ scrollView: NSScrollView) {
        let bounds = scrollView.contentView.bounds, insets = scrollView.contentInsets
        self.init(originY: bounds.origin.y, height: bounds.height, topInset: insets.top, bottomInset: insets.bottom)
    }
}

/// Whether the transcript follows its end, and where that puts the scroll origin.
///
/// It follows until the reader scrolls up, the pane loses focus, or the start of the answer (or
/// of the session's result) reaches the top of the window. Growth is glided to, and a shrink is
/// filled with blank space rather than scrolled back over.
///
/// Decides on numbers: the transcript tells it what happened, then scrolls, mounts rows and
/// tells its owner according to what it says. Nothing here reads a view or starts a timer.
final class ScrollFollowing {
    typealias Mode = StickyBottomState.Mode

    private var sticky = StickyBottomState()

    var mode: Mode { sticky.mode }
    var isLiveScrolling: Bool { sticky.isLiveScrolling }
    /// New content may move the view: it is pinned to the bottom and the reader isn't scrolling.
    var followsBottom: Bool { sticky.shouldProgrammaticallyPin }
    /// The pane was left at the bottom, and still is, or only just came back.
    var isPaused: Bool { mode == .pausedAway || mode == .resumingDwell }

    func isNearBottom(_ distance: CGFloat) -> Bool { distance <= sticky.bottomThreshold }

    /// `isPaneActive: false` stays paused, to follow once the pane is back.
    func pin(isPaneActive: Bool) { sticky.pinToBottom(isPaneActive: isPaneActive) }

    func unpin() { sticky.unpinForUserAction() }

    /// A turn started. `byReader` (they sent the prompt) follows it from wherever they are.
    /// False when the view stays as it is.
    func turnStarted(byReader: Bool, isPaneActive: Bool) -> Bool {
        guard byReader || (isPaneActive && mode == .resumingDwell) else { return false }
        pin(isPaneActive: isPaneActive)
        hasUnread = false
        return true
    }

    /// Asked for the bottom: neither the answer on screen nor the result's top may stop the jump.
    func jumpToBottom(isPaneActive: Bool, passing answerID: String?) {
        pin(isPaneActive: isPaneActive)
        hasUnread = false
        heldAnswerID = nil
        stopsAtResultTop = false
        doneAnswerID = answerID
    }

    /// The reader opened, selected or jumped to something: the view is theirs.
    func readerTookOver() {
        heldAnswerID = nil
        glide.reset()
        unpin()
    }

    // MARK: The reader scrolling

    func readerStartedScrolling() {
        glide.reset()
        sticky.didStartLiveScroll()
    }

    func readerStoppedScrolling(distanceFromBottom: CGFloat) {
        sticky.didEndLiveScroll(distanceFromBottom: distanceFromBottom)
        if mode == .pinnedToBottom { hasUnread = false }
    }

    struct Move {
        let isUp: Bool
        /// The end of the transcript was reached without a live scroll: nothing is unread.
        let reachedBottom: Bool
        /// The reader is above the bottom now, going up.
        let leftBottom: Bool
        let changedGlide: Bool
    }

    /// The scroll origin moved by `delta` and not by our doing. `canPin` is false when the pane
    /// is inactive and it was AppKit clamping, not the reader's wheel.
    func moved(by delta: CGFloat, distanceFromBottom distance: CGFloat, canPin: Bool) -> Move {
        // `distance + delta` is the distance before this move. Moving up from past the bottom
        // (negative distance) is the elastic bounce-back of an overshoot unless the move
        // lands above `unpinThreshold`; moving up from at or above the bottom always is.
        let isUp = delta < 0 && (distance + delta > -0.5 || distance > sticky.unpinThreshold)
        var changedGlide = false, reachedBottom = false
        if sticky.isLiveScrolling {
            sticky.didLiveScroll(distanceFromBottom: distance, movedUpward: isUp)
        } else {
            sticky.didLegacyWheelScroll(distanceFromBottom: distance, movedUpward: isUp, isPaneActive: canPin)
            if !isUp && glide.isActive {
                glide.clampToRemaining(distance)
                changedGlide = true
            }
            reachedBottom = mode == .pinnedToBottom
            if reachedBottom { hasUnread = false }
        }
        let leftBottom = isUp && mode == .userScrolledUp
        if leftBottom {
            glide.reset()
            changedGlide = true
        }
        return Move(isUp: isUp, reachedBottom: reachedBottom, leftBottom: leftBottom, changedGlide: changedGlide)
    }

    // MARK: Leaving the pane and coming back

    /// Pause after returning to a pane with new content before gently following again.
    var dwellDuration: TimeInterval = 0.8
    private var dwellCount = 0

    /// Ends the pause, if it is still the current one when it fires.
    struct DwellTimer {
        let delay: TimeInterval
        fileprivate let count: Int
    }

    /// The pane is no longer the one being read: hold the view where it is. True when it was
    /// following, or about to.
    @discardableResult
    func paneLeft() -> Bool {
        let wasFollowing = mode == .pinnedToBottom || mode == .resumingDwell
        sticky.didLeavePane()
        if wasFollowing { glide.reset() }
        return wasFollowing
    }

    enum Return {
        /// Nothing new, or nothing still arriving: be at the bottom at once.
        case land
        /// Already at the bottom.
        case follow
        /// Hold still for the reader to find their place first.
        case dwell(DwellTimer)
    }

    /// The paused pane is being read again. `distance` is to the end of the content.
    func paneReturned(distanceFromBottom distance: CGFloat, isLive: Bool) -> Return {
        if !hasUnread || !isLive {
            // Nothing new arrived while away; any gap from bottom is purely a viewport resize
            // or rewrap (e.g. opening ⌘J shell or a split), so snap cleanly back without dwelling.
            // What did arrive in a turn that has since finished is not streaming any more
            // either: gliding through it would look like the model writing it again, so land
            // where the glide would have ended (settling still stops at an answer's top).
            sticky.didReturnToPane(distanceFromBottom: 0)
            hasUnread = false
            return .land
        }
        guard sticky.didReturnToPane(distanceFromBottom: distance) == .resumingDwell else {
            hasUnread = false
            return .follow
        }
        hasUnread = true
        dwellCount += 1
        return .dwell(DwellTimer(delay: max(0, dwellDuration), count: dwellCount))
    }

    /// Whether the pause `timer` was started for is still going on.
    func isDue(_ timer: DwellTimer) -> Bool { mode == .resumingDwell && timer.count == dwellCount }

    func dwellOver() {
        sticky.didFinishResumingDwell()
        hasUnread = false
    }

    // MARK: Unread content

    /// New content arrived while the reader was scrolled up or away.
    private(set) var hasUnread = false
    private var showsJump = false

    func noteUnread() { hasUnread = true }

    /// Whether "Jump to bottom" should show now, when that is news. `distance` is to the end of
    /// the content; `liveEndIsBelow` is whether the end of a live turn is out of view below, if
    /// one is running.
    func jumpChange(
        viewport: TranscriptViewport?, contentHeight: CGFloat, distance: CGFloat, liveEndIsBelow: Bool?
    ) -> Bool? {
        let viewportHeight = viewport?.unobstructedHeight ?? 0
        // Not laid out yet: anything would seem to overflow it.
        if viewport != nil, viewportHeight <= 0 { return nil }
        let overflows = viewport != nil && contentHeight > viewportHeight + sticky.unpinThreshold
        if viewport != nil, hasUnread, !overflows || (mode != .pausedAway && distance <= sticky.unpinThreshold) {
            hasUnread = false
        }
        let shows: Bool
        if let liveEndIsBelow {
            // While running, Latest takes over as soon as the end scrolls out of view.
            // A glide can also leave it below the viewport, but the reader is still following.
            shows = mode != .pinnedToBottom && liveEndIsBelow
        } else {
            shows = sticky.showsJumpToBottom(
                hasUnread: hasUnread,
                distanceFromBottom: distance,
                viewportHeight: viewportHeight,
                currentlyVisible: showsJump,
                hasScrollableOverflow: overflows)
        }
        guard shows != showsJump else { return nil }
        showsJump = shows
        return shows
    }

    // MARK: Stopping at an answer

    /// Gap kept above a held answer's first line, or above the "Worked for" row over it.
    static let answerTopMargin: CGFloat = 12

    /// Following stops once the turn's answer reaches the top of the viewport, so streaming
    /// never scrolls an unread answer out of sight. Off by default; live panes, Peek
    /// and embedded transcripts (`EmbeddedTranscriptHostView`) turn it on.
    var holdsAtAnswers = false
    /// The answer following last stopped at or already passed; each answer holds once.
    private var doneAnswerID: String?
    /// The answer following is paused at, until the reader scrolls past its top or it folds.
    private(set) var heldAnswerID: String?

    var isHoldingAnswer: Bool { heldAnswerID != nil }

    /// An answer, and the scroll origin to read it from: its first line at the top, under the
    /// "Worked for" row if it has one.
    struct Answer {
        let messageID: String
        let originY: CGFloat
    }

    /// Highest origin following may reach before the turn's answer would scroll above the
    /// viewport, or nil when nothing limits it. An answer whose top is already above `originY`
    /// has been passed, so it never holds.
    private func holdLimit(_ latest: () -> Answer?, from originY: CGFloat) -> Answer? {
        guard holdsAtAnswers, let answer = latest(), answer.messageID != doneAnswerID else { return nil }
        if originY > answer.originY + 0.5 {
            doneAnswerID = answer.messageID
            return nil
        }
        return answer
    }

    /// Stop following with the answer's top at the top of the viewport. Content still streams
    /// in below it; the "Jump to bottom" pill says so.
    func hold(at messageID: String) {
        rest(at: messageID, passing: messageID)
        glide.reset()
        unpin()
    }

    /// The view was scrolled to an answer's top, to read it from there. `passed` is the
    /// answer following must not stop at again.
    func rest(at messageID: String, passing passed: String) {
        doneAnswerID = passed
        heldAnswerID = messageID
        hasUnread = true
    }

    /// The bottom shows the whole answer, so it can still hold if it keeps streaming.
    func holdAgain() { doneAnswerID = nil }

    /// The reader scrolled from a held answer, either way: from here it is an ordinary
    /// scroll-up, re-pinning once they reach the bottom, so a wheel notch down to keep reading
    /// never carries them past the rest of the answer.
    func releaseAnswer() { heldAnswerID = nil }

    /// Follow again once a held answer stops being the answer: a tool call after it made it
    /// narration (folded or not), so the model went back to work below it. Only while the view
    /// still rests where it held. False when it stays.
    func resumeFromHeldAnswer(isPaneActive: Bool, stillAnswers: (String) -> Bool) -> Bool {
        guard let held = heldAnswerID else { return false }
        guard mode == .userScrolledUp else {
            heldAnswerID = nil
            return false
        }
        guard !isLiveScrolling, !stillAnswers(held) else { return false }
        heldAnswerID = nil
        pin(isPaneActive: isPaneActive)
        // A background pane stays paused, with its unread content.
        if mode == .pinnedToBottom { hasUnread = false }
        return true
    }

    // MARK: Stopping at the session's result

    /// The result that just landed has not yet been read past its top.
    private var stopsAtResultTop = false

    /// A result arriving is read from its top: following stops there, once.
    func resultArrived() { stopsAtResultTop = true }

    func resultLeft() { stopsAtResultTop = false }

    /// Whether to stop at the scroll origin that puts the result's top edge at the top, instead
    /// of being carried on to its end. A result that fits below what is on screen shows whole
    /// and nothing stops.
    func stopsAtResult(topOriginY: CGFloat, originY: CGFloat) -> Bool {
        guard stopsAtResultTop else { return false }
        guard followsBottom else {
            // The reader took over (scrolled, or the answer hold stopped short): theirs now.
            stopsAtResultTop = false
            return false
        }
        guard originY > topOriginY + 0.5 else { return false }
        stopsAtResultTop = false
        glide.reset()
        unpin()
        return true
    }

    // MARK: Blank space below the content

    /// Blank space kept below the content so a pinned view never scrolls back up.
    ///
    /// When content at the bottom shrinks (a finished tool folding into its group, a new row
    /// measuring shorter than its estimate), moving the origin up to the new bottom would drag
    /// the whole scrollback downward on screen, against the direction it streams. Instead the
    /// document keeps its height and later growth fills the gap before scrolling resumes.
    private(set) var bottomSlack: CGFloat = 0
    /// Content height (without slack) when last placed, to tell shrink from growth.
    private var lastContentHeight: CGFloat = 0
    private var settlingDepth = 0

    /// The view is being put at the content's true bottom: shrinks leave no slack.
    var isSettling: Bool { settlingDepth > 0 }
    /// A settle that stopped at the answer's top stays there: measuring the rows below it must
    /// not carry the view on to the bottom.
    var isSettlingAtBottom: Bool { isSettling && !isHoldingAnswer }
    /// Growth takes up the slack without moving the view, wherever in the content it is.
    var growthFillsSlack: Bool { bottomSlack > 0 && isPaused }

    func growthFillsSlack(to contentHeight: CGFloat) -> Bool {
        growthFillsSlack && contentHeight > lastContentHeight + 0.5
    }

    func documentHeight(contentHeight: CGFloat, unobstructedHeight: CGFloat) -> CGFloat {
        max(contentHeight + bottomSlack, unobstructedHeight)
    }

    /// Drop the slack and forget the last content height, so the next pinned placement lands on
    /// the content's true bottom instead of reading a reload or resize as a streaming shrink.
    func dropSlack() {
        bottomSlack = 0
        lastContentHeight = 0
    }

    func beginSettling() { settlingDepth += 1 }

    func endSettling() { settlingDepth -= 1 }

    /// Remove the part of the slack below the viewport, leaving what it shows, so the document
    /// ends at the content again. Returns the new document height, if that changes it. Only
    /// blank space nobody sees goes, so nothing on screen moves.
    func trimUnreachedSlack(contentHeight: CGFloat, viewport: TranscriptViewport) -> CGFloat? {
        guard bottomSlack > 0 else { return nil }
        let reached = max(0, viewport.visibleBottom - contentHeight)
        guard reached < bottomSlack - 0.5 else { return nil }
        bottomSlack = reached
        return documentHeight(contentHeight: contentHeight, unobstructedHeight: viewport.unobstructedHeight)
    }

    // MARK: Gliding

    private var glide = SmoothScrollGlide(lagLimit: RevealQueue.scrollLagLimit)
    private var showsGlide = false
    /// Times arriving text, which the glide paces itself by.
    var clock: () -> TimeInterval = CACurrentMediaTime

    var isGliding: Bool { glide.isActive }
    /// Gently catching up after returning to a paused pane.
    var isResuming: Bool { glide.isResumeGlide && glide.isActive }
    /// The view is moving because the content is growing.
    var glidesWithGrowth: Bool { glide.isActive && !glide.isResumeGlide && followsBottom }

    /// How far the view still has to go to show the end of what just arrived.
    var glideDistance: CGFloat { glidesWithGrowth ? glide.remainingOffset : 0 }

    func stopGliding() { glide.reset() }

    func glideGently(over distance: CGFloat) { glide.startResumeGlide(offset: distance) }

    /// Whether the view is gliding with its end now, when that is news.
    func glideChange() -> Bool? {
        let active = glide.isActive && mode == .pinnedToBottom
        guard active != showsGlide else { return nil }
        showsGlide = active
        return active
    }

    // MARK: Where the scroll origin goes

    /// What a change of content height asks for.
    struct Change {
        /// The rows' height now, and the document's height before.
        let contentHeight: CGFloat
        let documentHeight: CGFloat
        let viewport: TranscriptViewport
        /// Go to the bottom, rather than move by `originDelta`.
        let pins: Bool
        let originDelta: CGFloat
        /// How much of the height change came from rows wholly above the viewport while pinned:
        /// it moves what is on screen, so the slack follows it instead of absorbing it
        /// (which left a blank gap under the last row, or nudged the rows on screen).
        let shiftAbove: CGFloat
        /// The view is on screen and growth may be glided to; a jump is never.
        let mayGlide: Bool
        /// Output is still arriving.
        let isLive: Bool
        /// Pixels per point.
        let scale: CGFloat
    }

    struct Placement {
        let documentHeight: CGFloat
        /// Not yet clamped to the document.
        let originY: CGFloat
        /// The answer to stop following at, once the view is there.
        let heldAnswerID: String?
        /// The glide has further to go, so frames are needed.
        let extendsGlide: Bool
        /// The glide was extended, shortened or stopped, or at least could have been.
        let touchesGlide: Bool
    }

    func place(_ change: Change, latestAnswer: () -> Answer?) -> Placement {
        let viewport = change.viewport, contentHeight = change.contentHeight
        if change.pins {
            // Slack that keeps the current origin exactly at the bottom. A shrink resets the
            // slack to that; growth and viewport changes may only lower it, so the gap fills
            // before the view scrolls on, and a taller viewport still reveals scrollback.
            // Settling on a reload's or resize's true bottom keeps no slack from rows measured
            // on the way: they shrink from estimates, not from content going away.
            let heightHoldingOrigin = viewport.originY + change.shiftAbove + viewport.height - viewport.bottomInset
            let holdingSlack = max(0, heightHoldingOrigin - contentHeight)
            bottomSlack = contentHeight < lastContentHeight - 0.5 && !isSettling
                ? holdingSlack
                : min(bottomSlack, holdingSlack)
        } else if growthFillsSlack {
            let growth = max(0, contentHeight - lastContentHeight)
            bottomSlack = max(0, bottomSlack - growth)
        }
        lastContentHeight = contentHeight
        let documentHeight = documentHeight(
            contentHeight: contentHeight, unobstructedHeight: viewport.unobstructedHeight)
        guard change.pins else {
            return Placement(
                documentHeight: documentHeight, originY: viewport.originY + change.originDelta, heldAnswerID: nil,
                extendsGlide: false, touchesGlide: false)
        }

        let bottomY = viewport.bottomOriginY(documentHeight: documentHeight)
        let deltaBelow = bottomY - viewport.bottomOriginY(documentHeight: change.documentHeight) - change.shiftAbove
        let shiftedY = viewport.originY + change.shiftAbove
        // Only a streaming turn starts a glide; one in flight when it ends still lands.
        let glides = change.mayGlide && (glide.isActive || (change.isLive && bottomY - shiftedY > 0.5))
        var originY = bottomY
        if glides {
            if deltaBelow > 0.5 {
                glide.addOffset(deltaBelow, at: clock())
            } else if deltaBelow < -0.5 {
                glide.absorbShrink(-deltaBelow)
            }
            originY = Self.pixelAligned(bottomY - glide.remainingOffset, scale: change.scale)
        } else {
            glide.reset()
        }
        var held: Answer?
        if let limit = holdLimit(latestAnswer, from: shiftedY), originY > limit.originY + 0.5 {
            originY = limit.originY
            held = limit
        }
        return Placement(
            documentHeight: documentHeight, originY: originY, heldAnswerID: held?.messageID,
            extendsGlide: glides && deltaBelow > 0.5, touchesGlide: true)
    }

    /// Glide on for `dt` seconds: the origin to show, and the answer to stop at once there.
    func step(
        by dt: TimeInterval, speed: CGFloat, documentHeight: CGFloat, viewport: TranscriptViewport,
        scale: CGFloat, latestAnswer: () -> Answer?
    ) -> (originY: CGFloat, heldAnswerID: String?) {
        let remaining = glide.step(dt: dt, speedMultiplier: speed)
        let originY = Self.pixelAligned(
            viewport.bottomOriginY(documentHeight: documentHeight) - remaining, scale: scale)
        if let limit = holdLimit(latestAnswer, from: viewport.originY), originY > limit.originY + 0.5 {
            return (limit.originY, limit.messageID)
        }
        return (originY, nil)
    }

    private static func pixelAligned(_ y: CGFloat, scale: CGFloat) -> CGFloat { round(y * scale) / scale }

    // MARK: Rows replaced

    /// A wholesale replace is a fresh view of the conversation, not something streaming in: the
    /// answer it lands on was not watched arriving, so following never holds at it.
    func rowsReplaced(passing answerID: String?) {
        heldAnswerID = nil
        doneAnswerID = answerID
        glide.reset()
        hasUnread = false
    }
}
