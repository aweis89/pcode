import CoreGraphics
import Foundation
import Testing
@testable import Pcode

/// Where the transcript scrolls to and why, over content that is only a height.
struct ScrollFollowingTests {
    /// A window 400 points tall over a document, moved and grown as the transcript would.
    private final class Page {
        let following = ScrollFollowing()
        var viewport = TranscriptViewport(originY: 0, height: 400)
        var contentHeight: CGFloat = 0
        var documentHeight: CGFloat = 0
        var answer: ScrollFollowing.Answer?
        var isLive = true
        var now: TimeInterval = 100

        init(content: CGFloat = 1000) {
            following.clock = { [unowned self] in now }
            place(content, mayGlide: false)
        }

        @discardableResult
        func place(
            _ content: CGFloat, by delta: CGFloat = 0, above: CGFloat = 0, mayGlide: Bool = true
        ) -> ScrollFollowing.Placement {
            let placement = following.place(
                .init(
                    contentHeight: content, documentHeight: documentHeight, viewport: viewport,
                    pins: following.followsBottom, originDelta: delta, shiftAbove: above, mayGlide: mayGlide,
                    isLive: isLive, scale: 2),
                latestAnswer: { answer })
            contentHeight = content
            documentHeight = placement.documentHeight
            viewport.originY = min(
                max(0, placement.originY), viewport.bottomOriginY(documentHeight: documentHeight))
            if let held = placement.heldAnswerID { following.hold(at: held) }
            return placement
        }

        /// Glide until it lands, or stops at an answer.
        func land() {
            for _ in 0..<2000 where following.isGliding {
                let step = following.step(
                    by: 1.0 / 60, speed: 1, documentHeight: documentHeight, viewport: viewport, scale: 2,
                    latestAnswer: { answer })
                viewport.originY = step.originY
                if let held = step.heldAnswerID { following.hold(at: held) }
            }
        }

        func wheel(_ delta: CGFloat, canPin: Bool = true) -> ScrollFollowing.Move {
            viewport.originY += delta
            return following.moved(
                by: delta, distanceFromBottom: viewport.distanceFromBottom(documentHeight: documentHeight),
                canPin: canPin)
        }

        func jump(viewport shown: TranscriptViewport? = nil, liveEndIsBelow: Bool? = nil) -> Bool? {
            following.jumpChange(
                viewport: shown ?? viewport, contentHeight: contentHeight,
                distance: viewport.distanceFromBottom(documentHeight: contentHeight), liveEndIsBelow: liveEndIsBelow)
        }
    }

    // MARK: Growing and shrinking

    @Test func growthIsGlidedToAndAJumpIsNot() {
        let page = Page()
        #expect(page.viewport.originY == 600)
        let grown = page.place(1100)
        #expect(grown.extendsGlide && grown.touchesGlide)
        #expect(page.viewport.originY == 600)
        #expect(page.following.glidesWithGrowth && !page.following.isResuming)
        #expect(page.following.glideChange() == true)
        #expect(page.following.glideChange() == nil)
        page.land()
        #expect(page.viewport.originY == 700)
        #expect(page.following.glideChange() == false)

        #expect(!page.place(1200, mayGlide: false).extendsGlide)
        #expect(page.viewport.originY == 800)
        // Nothing is arriving: a late change shows at once.
        page.isLive = false
        page.place(1300)
        #expect(page.viewport.originY == 900 && !page.following.isGliding)
    }

    /// A new pane has no size at first, and everything would seem to overflow it.
    @Test func aPaneNotLaidOutYetOffersNoJump() {
        let page = Page()
        page.following.paneLeft()
        page.following.noteUnread()
        #expect(page.jump(viewport: TranscriptViewport(originY: 0, height: 0)) == nil)
        // Once it has one, what is below the fold counts.
        #expect(page.jump() == true)
    }

    @Test func aGlideInFlightLandsAfterTheTurnEnds() {
        let page = Page()
        page.place(1100)
        page.isLive = false
        page.place(1150)
        #expect(page.following.isGliding && page.viewport.originY == 600)
        page.land()
        #expect(page.viewport.originY == 750)
    }

    @Test func aShrinkLeavesSlackThatGrowthFillsFirst() {
        let page = Page()
        page.place(900)
        #expect(page.viewport.originY == 600 && page.documentHeight == 1000)
        #expect(page.following.bottomSlack == 100)
        #expect(!page.place(960).extendsGlide)
        #expect(page.viewport.originY == 600 && page.following.bottomSlack == 40)
        page.place(1050)
        #expect(page.following.bottomSlack == 0)
        page.land()
        #expect(page.viewport.originY == 650)
    }

    @Test func rowsShrinkingAboveTheWindowTakeTheOriginAlong() {
        let page = Page()
        page.place(900, above: -100)
        #expect(page.viewport.originY == 500 && page.following.bottomSlack == 0)
        #expect(page.documentHeight == 900)
    }

    @Test func settlingEndsAtTheTrueBottomEvenWhenNested() {
        let page = Page()
        page.following.dropSlack()
        page.following.beginSettling()
        page.following.beginSettling()
        page.following.endSettling()
        #expect(page.following.isSettling && page.following.isSettlingAtBottom)
        page.place(1200, mayGlide: false)
        page.place(900, mayGlide: false)
        page.following.endSettling()
        #expect(!page.following.isSettling)
        #expect(page.following.bottomSlack == 0 && page.viewport.originY == 500)
    }

    @Test func aShortTranscriptFillsTheWindow() {
        let page = Page(content: 100)
        #expect(page.documentHeight == 400 && page.viewport.originY == 0)
        page.viewport.bottomInset = 100
        page.place(100, mayGlide: false)
        #expect(page.documentHeight == 300)
    }

    @Test func onlyTheReaderOrRowsAboveMoveAnUnpinnedView() {
        let page = Page()
        page.following.readerTookOver()
        #expect(!page.place(1400).touchesGlide)
        #expect(page.viewport.originY == 600)
        page.place(1450, by: 50)
        #expect(page.viewport.originY == 650)
    }

    @Test func slackOutOfViewIsTrimmed() {
        let page = Page()
        page.place(800)
        #expect(page.following.bottomSlack == 200)
        #expect(page.following.trimUnreachedSlack(contentHeight: 800, viewport: page.viewport) == nil)
        page.viewport.originY = 450
        #expect(page.following.trimUnreachedSlack(contentHeight: 800, viewport: page.viewport) == 850)
        page.viewport.originY = 100
        #expect(page.following.trimUnreachedSlack(contentHeight: 800, viewport: page.viewport) == 800)
        #expect(page.following.trimUnreachedSlack(contentHeight: 800, viewport: page.viewport) == nil)
    }

    // MARK: The reader

    @Test func wheelingUpStopsFollowingAndReachingTheEndResumes() {
        let page = Page()
        page.place(1100)
        let up = page.wheel(-30)
        #expect(up.isUp && up.leftBottom && up.changedGlide && !up.reachedBottom)
        #expect(page.following.mode == .userScrolledUp && !page.following.isGliding)
        page.following.noteUnread()
        let down = page.wheel(page.viewport.distanceFromBottom(documentHeight: page.documentHeight))
        #expect(!down.isUp && down.reachedBottom && !down.changedGlide)
        #expect(page.following.followsBottom && !page.following.hasUnread)
    }

    @Test func wheelingDownDuringAGlideNeverSnapsBack() {
        let page = Page()
        page.place(1100)
        #expect(page.wheel(60).changedGlide)
        page.land()
        #expect(page.viewport.originY == 700)
        #expect(page.wheel(0.6).isUp == false)
    }

    @Test func aBounceBackFromPastTheEndIsNotScrollingUp() {
        let page = Page()
        page.following.readerStartedScrolling()
        #expect(!page.following.followsBottom)
        _ = page.wheel(40)
        #expect(!page.wheel(-40).isUp)
        page.following.readerStoppedScrolling(distanceFromBottom: 0)
        #expect(page.following.followsBottom)
    }

    @Test func aPausedPaneIsNotPinnedByAppKitClamping() {
        let page = Page()
        #expect(page.following.paneLeft())
        _ = page.wheel(-1, canPin: false)
        #expect(page.following.mode == .pausedAway)
        _ = page.wheel(1, canPin: true)
        #expect(page.following.mode == .pinnedToBottom)
    }

    @Test func aPromptOfTheReadersOwnFollowsFromAnywhere() {
        let page = Page()
        page.following.readerTookOver()
        page.following.noteUnread()
        #expect(!page.following.turnStarted(byReader: false, isPaneActive: true))
        #expect(page.following.mode == .userScrolledUp && page.following.hasUnread)
        #expect(page.following.turnStarted(byReader: true, isPaneActive: true))
        #expect(page.following.followsBottom && !page.following.hasUnread)
        #expect(page.following.turnStarted(byReader: true, isPaneActive: false))
        #expect(page.following.mode == .pausedAway)
    }

    // MARK: Leaving and coming back

    /// A pane left at the bottom while 200 points arrived.
    private static func returned(isLive: Bool = true, unread: Bool = true) -> (Page, ScrollFollowing.Return) {
        let page = Page()
        #expect(page.following.paneLeft())
        page.place(1200)
        #expect(page.viewport.originY == 600)
        if unread { page.following.noteUnread() }
        return (page, page.following.paneReturned(distanceFromBottom: 200, isLive: isLive))
    }

    @Test func comingBackToNewOutputWaitsThenGlides() {
        let (page, back) = Self.returned()
        guard case .dwell(let timer) = back else {
            Issue.record("expected a pause")
            return
        }
        #expect(timer.delay == 0.8 && page.following.isDue(timer))
        #expect(page.following.mode == .resumingDwell && page.following.hasUnread)
        page.following.dwellOver()
        #expect(!page.following.isDue(timer))
        page.following.glideGently(over: 200)
        #expect(page.following.isResuming && !page.following.glidesWithGrowth)
        page.land()
        #expect(page.viewport.originY == 800)
    }

    @Test func aPauseThatWasCutShortNeverFires() {
        let (page, back) = Self.returned()
        guard case .dwell(let first) = back else {
            Issue.record("expected a pause")
            return
        }
        #expect(page.following.paneLeft())
        #expect(!page.following.isDue(first))
        guard case .dwell(let second) = page.following.paneReturned(distanceFromBottom: 200, isLive: true) else {
            Issue.record("expected another pause")
            return
        }
        #expect(!page.following.isDue(first) && page.following.isDue(second))
        page.following.readerTookOver()
        #expect(!page.following.isDue(second))
    }

    @Test func comingBackToNothingNewOrAFinishedTurnLandsAtOnce() {
        for (isLive, unread) in [(true, false), (false, true)] {
            let (page, back) = Self.returned(isLive: isLive, unread: unread)
            guard case .land = back else {
                Issue.record("expected to land")
                return
            }
            #expect(page.following.followsBottom && !page.following.hasUnread)
        }
        let page = Page()
        _ = page.following.paneLeft()
        page.following.noteUnread()
        guard case .follow = page.following.paneReturned(distanceFromBottom: 5, isLive: true) else {
            Issue.record("already at the bottom")
            return
        }
        #expect(!page.following.hasUnread)
    }

    @Test func aPausedPaneKeepsStillWhileGrowthFillsItsSlack() {
        let page = Page()
        page.place(900)
        #expect(!page.following.growthFillsSlack)
        _ = page.following.paneLeft()
        #expect(page.following.growthFillsSlack && !page.following.growthFillsSlack(to: 900))
        #expect(page.following.growthFillsSlack(to: 930))
        page.place(930)
        #expect(page.following.bottomSlack == 70 && page.documentHeight == 1000 && page.viewport.originY == 600)
        #expect(!Page().following.isPaused)
    }

    @Test func aReaderWhoScrolledUpIsLeftAlone() {
        let page = Page()
        page.following.readerTookOver()
        #expect(!page.following.paneLeft())
        #expect(page.following.mode == .userScrolledUp)
    }

    // MARK: Stopping at an answer

    private static func answering(at top: CGFloat = 700) -> Page {
        let page = Page()
        page.following.holdsAtAnswers = true
        page.answer = .init(messageID: "a", originY: top)
        return page
    }

    @Test func followingStopsAtTheAnswersTop() {
        let page = Self.answering()
        page.place(1300)
        #expect(!page.following.isHoldingAnswer)
        page.land()
        #expect(page.viewport.originY == 700)
        #expect(page.following.isHoldingAnswer && page.following.mode == .userScrolledUp && page.following.hasUnread)
        // Once only.
        page.following.jumpToBottom(isPaneActive: true, passing: "a")
        #expect(!page.following.isHoldingAnswer && !page.following.hasUnread)
        page.place(1400)
        page.land()
        #expect(page.viewport.originY == 1000 && page.following.followsBottom)
        page.following.holdAgain()
        page.answer = .init(messageID: "a", originY: 1050)
        page.place(1600)
        page.land()
        #expect(page.viewport.originY == 1050)
    }

    @Test func aJumpWithoutAGlideStopsThereToo() {
        let page = Self.answering()
        #expect(page.place(1300, mayGlide: false).heldAnswerID == "a")
        #expect(page.viewport.originY == 700)
        page.following.beginSettling()
        #expect(!page.following.isSettlingAtBottom)
    }

    @Test func anAnswerAlreadyPassedNeverHolds() {
        let page = Self.answering(at: 500)
        #expect(page.place(1300, mayGlide: false).heldAnswerID == nil)
        #expect(page.viewport.originY == 900)
        // Even if it comes back below, as when rows above it open.
        page.answer = .init(messageID: "a", originY: 950)
        #expect(page.place(1500, mayGlide: false).heldAnswerID == nil)
        page.answer = .init(messageID: "b", originY: 1200)
        #expect(page.place(1700, mayGlide: false).heldAnswerID == "b")
    }

    @Test func workAfterAHeldAnswerIsFollowedAgain() {
        let page = Self.answering()
        page.place(1300, mayGlide: false)
        func resume(stillAnswers: Bool = false, isPaneActive: Bool = true) -> Bool {
            page.following.resumeFromHeldAnswer(isPaneActive: isPaneActive, stillAnswers: { _ in stillAnswers })
        }
        #expect(!resume(stillAnswers: true))
        #expect(resume())
        #expect(page.following.followsBottom && !page.following.hasUnread && !page.following.isHoldingAnswer)
        #expect(!resume())

        page.following.hold(at: "b")
        #expect(resume(isPaneActive: false))
        #expect(page.following.mode == .pausedAway && page.following.hasUnread)

        // Once the reader has scrolled, the view is theirs.
        page.following.hold(at: "c")
        page.following.releaseAnswer()
        #expect(!resume() && page.following.mode == .userScrolledUp)
    }

    @Test func replacedRowsLandWithoutHoldingAtTheirAnswer() {
        let page = Self.answering()
        page.place(1300)
        page.following.noteUnread()
        page.following.rowsReplaced(passing: "a")
        #expect(!page.following.isGliding && !page.following.hasUnread)
        #expect(page.place(1300, mayGlide: false).heldAnswerID == nil)
    }

    // MARK: Stopping at the result

    @Test func aTallResultIsReadFromItsTopOnce() {
        let following = Page().following
        #expect(!following.stopsAtResult(topOriginY: 100, originY: 500))
        following.resultArrived()
        // It fits so far; measured taller, it doesn't.
        #expect(!following.stopsAtResult(topOriginY: 500, originY: 500))
        #expect(following.stopsAtResult(topOriginY: 400, originY: 500))
        #expect(following.mode == .userScrolledUp)
        following.pin(isPaneActive: true)
        #expect(!following.stopsAtResult(topOriginY: 400, originY: 500))
    }

    @Test func aResultIsNotStoppedAtForAReaderElsewhere() {
        let following = Page().following
        following.resultArrived()
        following.unpin()
        #expect(!following.stopsAtResult(topOriginY: 400, originY: 500))
        following.pin(isPaneActive: true)
        #expect(!following.stopsAtResult(topOriginY: 400, originY: 500))
        following.resultArrived()
        following.resultLeft()
        #expect(!following.stopsAtResult(topOriginY: 400, originY: 500))
        following.resultArrived()
        following.jumpToBottom(isPaneActive: true, passing: nil)
        #expect(!following.stopsAtResult(topOriginY: 400, originY: 500))
    }

    // MARK: The pill

    @Test func thePillShowsForUnreadOrADistance() {
        let page = Page(content: 2000)
        #expect(page.jump() == nil)
        page.following.readerTookOver()
        page.viewport.originY -= 100
        #expect(page.jump() == nil)
        page.following.noteUnread()
        #expect(page.jump() == true)
        #expect(page.jump() == nil)
        // At the end there is nothing left to read.
        page.viewport.originY += 100
        #expect(page.jump() == false)
        #expect(!page.following.hasUnread)
        page.viewport.originY -= 201
        #expect(page.jump() == true)
    }

    @Test func thePhaseLineOutOfViewShowsThePillUnlessFollowing() {
        let page = Page(content: 2000)
        #expect(page.jump(liveEndIsBelow: true) == nil)
        page.following.readerTookOver()
        #expect(page.jump(liveEndIsBelow: false) == nil)
        #expect(page.jump(liveEndIsBelow: true) == true)
    }

    // MARK: The viewport

    @Test func insetsAreCoveredNotScrolledInto() {
        let viewport = TranscriptViewport(originY: 550, height: 400, topInset: 10, bottomInset: 90)
        #expect(viewport.unobstructedHeight == 300)
        #expect(viewport.visibleBottom == 860)
        #expect(viewport.bottomOriginY(documentHeight: 1000) == 690)
        #expect(viewport.distanceFromBottom(documentHeight: 1000) == 140)
        #expect(viewport.bottomOriginY(documentHeight: 100) == -10)
    }
}
