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
}
