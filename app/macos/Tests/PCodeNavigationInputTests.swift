import AppKit
import Testing
@testable import Ghostty

struct PCodeNavigationInputTests {
    typealias Direction = PCodeNavigationDirection

    @Test func shortcutsLeaveTabSwitchingAndMiddleClickAlone() {
        #expect(Direction.shortcut("[", modifiers: .command) == .back)
        #expect(Direction.shortcut("]", modifiers: [.command, .capsLock]) == .forward)
        #expect(Direction.shortcut("[", modifiers: [.command, .shift]) == nil)
        #expect(Direction.shortcut("]", modifiers: [.command, .option]) == nil)
        #expect(Direction.shortcut("]", modifiers: []) == nil)
        #expect(Direction.mouseButton(2) == nil)
        #expect(Direction.mouseButton(3) == .back)
        #expect(Direction.mouseButton(4) == .forward)
    }

    @Test func onlyFirstNonzeroDeltaCanClaimGesture() {
        var swipe = PCodeNavigationSwipe()
        #expect(swipe.begin(phase: .changed, dx: 12, dy: 0) == nil)
        #expect(swipe.begin(phase: .began, dx: 1, dy: 3) == nil)
        #expect(swipe.begin(phase: .changed, dx: 20, dy: 1) == nil)
        #expect(swipe.begin(phase: .began, dx: 0, dy: 0) == nil)
        #expect(swipe.begin(phase: .changed, dx: -5, dy: 1) == .forward)
        #expect(swipe.begin(phase: .changed, dx: 10, dy: 0) == nil)
        #expect(swipe.begin(phase: .began, dx: 3, dy: 0) == .back)
        #expect(swipe.begin(phase: .cancelled, dx: -4, dy: 0) == nil)
    }

    @Test func reversingOrLiftingBeforeSettlingDoesNotNavigate() {
        #expect(!Direction.back.commits(progress: 1, complete: false))
        #expect(!Direction.back.commits(progress: 0, complete: true))
        #expect(!Direction.forward.commits(progress: 0, complete: true))
        #expect(Direction.back.commits(progress: 1, complete: true))
        #expect(Direction.forward.commits(progress: -1, complete: true))
    }

    @MainActor @Test func nestedScrollAtEitherBoundaryStillOwnsSwipe() {
        let outer = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        outer.documentView = document
        let column = NSScrollView(frame: NSRect(x: 0, y: 0, width: 180, height: 400))
        document.addSubview(column)
        let card = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 800))
        column.documentView = card
        #expect(PCodeNavigationSwipe.reserved(card, forScroll: true))
        #expect(!PCodeNavigationSwipe.reserved(card, forScroll: true, boardDirection: .back))
        #expect(PCodeNavigationSwipe.reserved(card, forScroll: true, boardDirection: .forward))
        outer.contentView.scroll(to: CGPoint(x: 800 - outer.contentSize.width, y: 0))
        #expect(PCodeNavigationSwipe.reserved(card, forScroll: true, boardDirection: .back))
        #expect(!PCodeNavigationSwipe.reserved(card, forScroll: true, boardDirection: .forward))
        #expect(PCodeNavigationSwipe.reserved(card, forScroll: true))
        #expect(!PCodeNavigationSwipe.reserved(card, forScroll: false))
        document.setFrameSize(outer.contentSize)
        #expect(!PCodeNavigationSwipe.reserved(card, forScroll: true))
        column.setAccessibilityIdentifier("pcode.rowSwipe")
        #expect(PCodeNavigationSwipe.reserved(card, forScroll: true))
    }
}
