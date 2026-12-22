import Foundation
import Testing
@testable import Pcode

struct PCodeSessionSplitTests {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    private func split(_ ids: UUID...) -> PCodeSessionSplit {
        var split = PCodeSessionSplit()
        split.select(ids[0])
        ids.dropFirst().forEach { split.open($0) }
        return split
    }

    @Test func openingKeepsFocusAndSelectingReplacesOnlyTheFocusedColumn() {
        var split = split(a, b)
        let slots = split.columns.map(\.id)
        #expect(split.paneIDs == [a, b] && split.neighbour(1) == b)

        split.select(c)
        #expect(split.paneIDs == [c, b])
        // The column outlives the session in it, so its views stay mounted.
        #expect(split.columns.map(\.id) == slots)

        // Selecting a session already showing moves focus instead of the layout.
        split.select(b)
        #expect(split.paneIDs == [c, b] && split.focusedID == slots[1])
        split.select(nil)
        #expect(split.columns.isEmpty)
    }

    @Test func aFourthSessionTakesTheLastUnfocusedColumn() {
        var split = split(a, b, c)
        split.open(d)
        #expect(split.paneIDs == [a, b, d])
        split.select(d)
        split.open(c)
        #expect(split.paneIDs == [a, c, d])
        split.open(a)
        #expect(split.paneIDs == [a, c, d])
    }

    @Test func removingTheFocusedColumnMovesFocusBeside() {
        var split = split(a, b, c)
        #expect(split.remove(b) == nil && split.paneIDs == [a, c])
        split.select(c)
        #expect(split.remove(c) == a && split.paneIDs == [a])
        // The last session is not a split's to close.
        #expect(split.remove(a) == nil && split.paneIDs == [a])
    }

    @Test func rotatingMovingAndDraggingReorderWithoutLosingFocus() {
        var split = split(a, b, c)
        split.rotate()
        #expect(split.paneIDs == [c, a, b] && split.neighbour(-1) == c)
        split.moveFocused(1)
        #expect(split.paneIDs == [c, b, a])
        split.moveFocused(1)
        #expect(split.paneIDs == [c, b, a] && split.neighbour(1) == nil)
        split.move(split.columns[2].id, onto: split.columns[0].id)
        #expect(split.paneIDs == [a, c, b])
        split.move(UUID(), onto: split.columns[0].id)
        #expect(split.paneIDs == [a, c, b])
    }

    @Test func columnsWithoutRoomWaitAndZoomShowsTheFocusedOne() {
        var split = split(a, b, c)
        func shown(_ width: CGFloat, minimum: Int = 2) -> [UUID] {
            split.visible(in: width, comfortable: 560, minimum: minimum).map(\.paneID)
        }
        #expect(shown(1700) == [a, b, c])
        #expect(shown(1600) == [a, b])
        #expect(shown(700) == [a, b])
        #expect(shown(700, minimum: 1) == [a])
        split.select(c)
        #expect(shown(1600) == [a, c])
        split.toggleZoom()
        #expect(shown(1700) == [c])
        // Zoom follows focus, and opening a session shows it.
        split.select(a)
        #expect(shown(1700) == [a])
        split.remove(b)
        split.open(b)
        #expect(!split.zoomed && split.paneIDs == [a, c, b])
    }

    @Test func openPreviewSaysWhetherItAddsOrReplaces() {
        func alongside(_ before: PCodeSessionSplit, _ id: UUID, shown: [UUID], after: [UUID]) -> PCodeOpenPreview {
            var next = before
            next.open(id)
            return PCodeOpenPreview(opening: id, from: before, showing: shown, to: next, showing: after)
        }
        let names = [a: "A", b: "B", c: "C", d: "D"]
        func caption(_ preview: PCodeOpenPreview) -> String { preview.caption { names[$0] ?? "?" } }

        let added = alongside(split(a), b, shown: [a], after: [a, b])
        #expect(added.effect == .add && added.columns == 2 && added.landing == 1)
        #expect(caption(added) == "Add a column on the right")

        let replaced = alongside(split(a, b, c), d, shown: [a, b, c], after: [a, b, d])
        #expect(replaced.effect == .replace && replaced.removed == c && replaced.landing == 2)
        #expect(caption(replaced) == "Replace right: C")
        #expect(replaced.menuTitle { names[$0] ?? "?" } == "Open Alongside, Replacing “C”")

        // No room for a third: the split keeps B, but it goes off screen.
        let hiding = alongside(split(a, b), c, shown: [a, b], after: [a, c])
        #expect(hiding.effect == .replace && hiding.removed == nil && hiding.hidden == b)
        #expect(caption(hiding) == "Replace right: B")
        #expect(hiding.explanation { names[$0] ?? "?" }.contains("“B” stays in the split"))

        // One off screen leaves the split and one on screen goes out of sight: name the one seen to go.
        let both = alongside(split(a, b, c), d, shown: [a, b], after: [a, d])
        #expect(both.removed == c && both.hidden == b && caption(both) == "Replace right: B")

        // Opening takes the focused column, or goes to the one the session already has.
        let before = split(a, b)
        var after = before
        after.select(c)
        let opened = PCodeOpenPreview(opening: c, from: before, showing: [a, b], to: after, showing: [c, b])
        #expect(caption(opened) == "Replace left: A")
        #expect(alongside(before, b, shown: [a, b], after: [a, b]).effect == .focus)

        var alone = split(a)
        alone.select(b)
        #expect(PCodeOpenPreview(opening: b, from: split(a), showing: [a], to: alone, showing: [b]).effect == .show)
    }

    @Test @MainActor func spotlightWaitsOnceThenFollowsThePointer() {
        let spotlight = PCodeColumnSpotlight()
        spotlight.show(a, .hovered)
        #expect(spotlight.target == nil)
        // Swept past before the dwell was up.
        spotlight.hide(a, .hovered)
        spotlight.reveal()
        #expect(spotlight.target == nil)

        spotlight.show(a, .hovered)
        spotlight.reveal()
        #expect(spotlight.target?.paneID == a)
        // The next row's enter can come before this one's exit.
        spotlight.show(b, .hovered)
        spotlight.hide(a, .hovered)
        #expect(spotlight.target?.paneID == b)
        spotlight.clear(.replacing)
        #expect(spotlight.target?.paneID == b)
        spotlight.clear(.hovered)
        #expect(spotlight.target == nil)
    }

    @Test @MainActor func hoveringOutlinesOnlyThatSessionAndOnlyBesideOthers() {
        let spotlight = PCodeColumnSpotlight()
        spotlight.show(a, .hovered)
        spotlight.reveal()
        #expect(spotlight.reason(for: a, alone: false) == .hovered)
        #expect(spotlight.reason(for: b, alone: false) == nil)
        #expect(spotlight.reason(for: a, alone: true) == nil)
        // Beside a Browser, the one session on screen can still be the one that goes.
        spotlight.show(a, .replacing)
        #expect(spotlight.reason(for: a, alone: true) == .replacing)
    }

    @Test func columnsOnScreenAlwaysShareTheWidthEqually() {
        #expect(PCodeSessionSplit.columnWidth(count: 3, in: 1816, gap: 8) == 600)
        #expect(PCodeSessionSplit.columnWidth(count: 2, in: 1208, gap: 8) == 600)
        #expect(PCodeSessionSplit.columnWidth(count: 3, in: 616, gap: 8) == 200)
        #expect(PCodeSessionSplit.columnWidth(count: 1, in: 900, gap: 8) == 900)
        #expect(PCodeSessionSplit.columnWidth(count: 3, in: 0, gap: 8) == 0)
    }

    @Test func restoringDropsDuplicatesAndFallsBackToTheSelection() {
        let restored = PCodeSessionSplit.restored([a, b, a], selected: b)
        #expect(restored.paneIDs == [a, b] && restored.neighbour(-1) == a)
        #expect(PCodeSessionSplit.restored([a, c], selected: b).paneIDs == [b])
    }

    @Test func namesShareTheTitleBarOnlyWhenEveryOneFits() throws {
        let split = split(a, b)
        let span = PCodeSessionTitles.Span(detailMinX: 250, detailWidth: 1254, leading: 170, trailing: 1380)
        func slots(_ width: CGFloat, minX: CGFloat = 250, controls: CGFloat = 150) -> [PCodeSessionTitles.Slot]? {
            PCodeSessionTitles.slots(
                for: split.columns, width: width, minX: minX, gap: 8, controls: controls, in: span)
        }

        let wide = try #require(slots(623))
        #expect(wide.map(\.paneID) == [a, b] && wide.map(\.minX) == [250, 881] && wide.map(\.width) == [623, 623])
        // Squeezed by the controls over the last column: every name gets a row, not just that one.
        #expect(slots(623, controls: 340) == nil)

        // With the sidebar hidden, the first name starts past the window's own buttons.
        let hidden = try #require(slots(700, minX: 8))
        #expect(hidden.map(\.minX) == [170, 716] && hidden[0].width == 538)

        // The last name gives way to the real controls, which leave it its minimum.
        let titles = PCodeSessionTitles(slots: wide, hiddenCount: 0)
        #expect(titles.visibleWidth(of: wide[0], controlsWidth: 200, in: span) == 623)
        #expect(titles.visibleWidth(of: wide[1], controlsWidth: 200, in: span) == 289)
        let most = titles.maxControlsWidth(in: span)
        #expect(titles.visibleWidth(of: wide[1], controlsWidth: most, in: span) == PCodeSessionTitles.minTitleWidth)
    }
}
