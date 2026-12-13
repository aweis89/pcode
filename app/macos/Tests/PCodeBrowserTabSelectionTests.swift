import AppKit
import Testing
@testable import Ghostty

struct PCodeBrowserTabSelectionTests {
    private let rows = (0..<5).map { _ in UUID() }

    @Test
    func plainClickOpensAndClearsWhileModifiedClicksOnlySelect() {
        var selection = PCodeBrowserTabSelection()
        let opensOnToggle = selection.click(rows[1], .toggle, current: rows[0], in: rows)
        #expect(!opensOnToggle)
        // The open tab joins the first Command-click so the pair can be acted on.
        #expect(selection.ids == [rows[0], rows[1]])
        let opensOnRemoval = selection.click(rows[0], .toggle, current: rows[0], in: rows)
        #expect(!opensOnRemoval)
        #expect(selection.ids == [rows[1]])
        let opensOnClick = selection.click(rows[3], .plain, current: rows[0], in: rows)
        #expect(opensOnClick)
        #expect(selection.isEmpty)
    }

    @Test
    func shiftExtendsFromTheAnchorOverVisibleRowsOnly() {
        var selection = PCodeBrowserTabSelection()
        _ = selection.click(rows[1], .plain, current: nil, in: rows)
        _ = selection.click(rows[3], .extend, current: rows[1], in: rows)
        #expect(selection.ids == Set(rows[1...3]))
        _ = selection.click(rows[0], .extend, current: rows[1], in: rows)
        #expect(selection.ids == Set(rows[0...1]))
        // A row hidden in a collapsed group is never swept into a range.
        let visible = [rows[0], rows[1], rows[4]]
        _ = selection.click(rows[4], .extend, current: rows[1], in: visible)
        #expect(selection.ids == [rows[1], rows[4]])
        #expect(PCodeBrowserTabSelection.Click([.shift, .command]) == .extend)
        #expect(PCodeBrowserTabSelection.Click(.command) == .toggle)
    }

    @Test
    func targetsUseTheSelectionOnlyWhenTheGestureStartsInsideIt() {
        var selection = PCodeBrowserTabSelection()
        selection.select([rows[3], rows[1]])
        let order = rows + rows
        #expect(selection.targets(for: rows[3], in: order) == [rows[1], rows[3]])
        #expect(selection.targets(for: rows[2], in: order) == [rows[2]])
        selection.prune(keeping: [rows[3]])
        #expect(selection.ids == [rows[3]])
    }

    @Test
    func dragPayloadRoundTripsAndDropsClosedOrForeignTabs() {
        let payload = PCodeBrowserTabDrag.payload([rows[2], rows[0], rows[2]])
        #expect(PCodeBrowserTabDrag.ids(from: payload) == [rows[2], rows[0]])
        #expect(PCodeBrowserTabDrag.ids(from: "https://example.org").isEmpty)
        // Single-tab drags from before multi-select still parse.
        #expect(PCodeBrowserTabDrag.ids(from: "pcode-tab:\(rows[1].uuidString)") == [rows[1]])
        let live: Set = [rows[0], rows[1]]
        #expect(PCodeBrowserTabDrag.ids(from: [payload, "pcode-tab:\(rows[1].uuidString)"], among: live)
            == [rows[0], rows[1]])
    }
}
