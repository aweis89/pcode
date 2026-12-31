import AppKit
import Foundation
import Testing
@testable import Pcode

/// Sorting a table by clicking a heading.
@MainActor struct TableSortingTests {
    // MARK: Order

    private func sorted(_ cells: [String], down: Bool = false) -> [String] {
        TableSort(column: 0, isDescending: down).order(of: cells).map { cells[$0] }
    }

    @Test(arguments: [
        ["9", "10", "100"],
        ["-5", "−2", "0", "+3"],
        ["$900", "$1,250", "$12,000.50"],
        ["2%", "10%", "95.5%"],
        ["800 KB", "1.5 MB", "2 GB"],
        ["900 KiB", "1 MiB"],
        ["450 ms", "1.2 s", "3 min", "2 h"],
        ["950", "1.2k", "3M"],
        ["$900K", "$1.2M", "$3B"],
        ["4K", "3M", "1.2G"],
        ["9 MB/s", "1 GB/s"],
        // Nothing needs no unit.
        ["0", "5 ms", "1 s"],
        ["1,00,000", "2,00,000"],
        // Text, with the numbers in it read as people do.
        ["Item 2", "item 10", "Zebra"],
        ["2026-01-09", "2026-02-01"],
        ["v1.9", "v1.10"],
    ]) func smallestFirst(_ cells: [String]) {
        #expect(sorted(cells.reversed()) == cells)
        #expect(sorted(cells, down: true) == cells.reversed())
    }

    @Test func emptyCellsComeLastEitherWay() {
        let cells = ["", "3", "–", "20", "n/a", "1"]
        #expect(sorted(cells) == ["1", "3", "20", "", "–", "n/a"])
        #expect(sorted(cells, down: true) == ["20", "3", "1", "", "–", "n/a"])
    }

    @Test func rowsAlikeKeepTheirOrder() {
        #expect(TableSort(column: 0).order(of: ["b", "a", "b", "a"]) == [1, 3, 0, 2])
        #expect(TableSort(column: 0, isDescending: true).order(of: ["b", "a", "b", "a"]) == [0, 2, 1, 3])
    }

    /// Sizes that can't be told apart for sure are never compared as numbers.
    @Test func unclearNumbersAreText() {
        // A comma that may be a decimal point, two currencies, and units of different things.
        for cells in [["1,5", "1,25"], ["$5", "€3"], ["5 ms", "3 MB"], ["5 MB", "3 MB/s"], ["5", "3 ms"], ["4K", "512B"]] {
            #expect(sorted(cells) == cells.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "\(cells)")
        }
        #expect(ColumnAlignment.figure("1,5") == nil && ColumnAlignment.figure("1,234")?.amount == 1234)
    }

    // MARK: Clicking

    private static let table = """
    | Build | Time | Notes |
    |---|---|---|
    | web | 12 s | a long note that wraps over more than one line because there is so very much to say about this one build of all |
    | app | 90 ms | short |
    | docs | | none |
    | api | 3 min | |
    """

    @MainActor private final class Fixture {
        let scroll: TranscriptScrollView
        let window: NSWindow
        var doc: TranscriptDocumentView { scroll.transcriptDocumentView }
        var view: TableBlockView { get throws { try #require(doc.mountedRow(forItemID: "t") as? TableBlockView) } }
        var grid: TableGridView { get throws { try #require(try view.scrollView.documentView as? TableGridView) } }
        let table: MarkdownTable

        init(_ markdown: String = TableSortingTests.table, width: CGFloat = 720) throws {
            guard case .table(let parsed)? = TranscriptMarkdown.parseBlocks(markdown).first else { throw CancellationError() }
            table = parsed
            scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
            scroll.frame = CGRect(x: 0, y: 0, width: width, height: 500)
            window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            doc.setItems([
                TranscriptItem(id: "t", payload: .table(table)),
                TranscriptItem(id: "p", payload: .prose(markdown: "After it", referenceDefinitions: "", copyMarkdown: nil)),
            ], pinToBottom: false)
            scroll.layoutSubtreeIfNeeded()
        }

        /// The middle of a column's heading, in the transcript.
        func heading(_ column: Int) throws -> CGPoint {
            let grid = try grid
            let x = TableGridView.leadingInset + grid.columnWidths.prefix(column).reduce(0, +)
                + TableMetrics.columnGap * CGFloat(column) + 6
            return doc.convert(CGPoint(x: x, y: grid.rowHeights[0] / 2), from: grid)
        }

        /// As the window would: to whatever is under the pointer.
        func send(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: doc.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
            let target = try #require(doc.hitTest(doc.convert(point, to: doc.superview)))
            switch type {
            case .leftMouseDown: target.mouseDown(with: event)
            case .leftMouseDragged: target.mouseDragged(with: event)
            case .leftMouseUp: target.mouseUp(with: event)
            default: doc.mouseMoved(with: event)
            }
        }

        func click(_ column: Int, clicks: Int = 1) throws {
            try send(.leftMouseDown, heading(column), clicks: clicks)
            try send(.leftMouseUp, heading(column), clicks: clicks)
        }

        /// The first column as it is on screen, without its heading.
        var names: [String] { get throws { try grid.cells.dropFirst().map { $0[0].storage.string } } }
    }

    @Test func eachClickIsAnotherOrder() throws {
        let fixture = try Fixture()
        #expect(try fixture.names == ["web", "app", "docs", "api"])
        try fixture.click(1)
        #expect(try fixture.names == ["app", "web", "api", "docs"])
        // Quick clicks count too, rather than selecting a word.
        try fixture.click(1, clicks: 2)
        #expect(try fixture.names == ["api", "web", "app", "docs"])
        #expect(fixture.doc.selectedPlainText().isEmpty)
        try fixture.click(1)
        #expect(try fixture.names == ["web", "app", "docs", "api"])
        #expect(try fixture.grid.sort == nil)
        // Another column starts over.
        try fixture.click(1)
        try fixture.click(0)
        #expect(try fixture.names == ["api", "app", "docs", "web"])
    }

    @Test func nothingBelowMoves() throws {
        let fixture = try Fixture()
        let before = fixture.doc.layoutEngine.entries.map { [$0.yOffset, $0.height] }
        let widths = try fixture.grid.columnWidths, heights = try fixture.grid.rowHeights
        // One row wraps, so sorting does move heights about inside.
        #expect(Set(heights.dropFirst()).count > 1)
        for _ in 0..<3 {
            for column in 0..<3 {
                try fixture.click(column)
                #expect(fixture.doc.layoutEngine.entries.map { [$0.yOffset, $0.height] } == before)
                #expect(try fixture.grid.columnWidths == widths)
                #expect(try fixture.grid.rowHeights.reduce(0, +) == heights.reduce(0, +))
                #expect(try fixture.view.frame.height == before[0][1])
            }
        }
    }

    @Test func theAnswerKeepsItsOrder() throws {
        let fixture = try Fixture()
        try fixture.click(1)
        guard case .table(let kept) = fixture.doc.items[0].payload else { throw CancellationError() }
        #expect(kept == fixture.table)
        #expect(kept.markdown.contains("| web | 12 s |"))
        // A selection copies the rows as the reader sees them.
        #expect(fixture.doc.plainTextForCopy(at: 0).hasPrefix("Build\tTime\tNotes\napp\t90 ms\tshort\nweb"))
        // A new session starts as written.
        fixture.doc.setItems(fixture.doc.items, pinToBottom: false)
        #expect(try fixture.names == ["web", "app", "docs", "api"])
    }

    @Test func aDragOverAHeadingSelectsIt() throws {
        let fixture = try Fixture()
        let start = try fixture.heading(0)
        try fixture.send(.leftMouseDown, start)
        try fixture.send(.leftMouseDragged, CGPoint(x: start.x + 60, y: start.y))
        try fixture.send(.leftMouseUp, CGPoint(x: start.x + 60, y: start.y))
        #expect(!fixture.doc.selectedPlainText().isEmpty)
        #expect(try fixture.names == ["web", "app", "docs", "api"])
    }

    @Test func theHeadingShowsTheDirection() throws {
        let fixture = try Fixture()
        try fixture.send(.mouseMoved, fixture.heading(2))
        #expect(try fixture.grid.hoveredHeading == 2)
        try fixture.send(.mouseMoved, CGPoint(x: fixture.heading(2).x, y: fixture.heading(2).y + 40))
        #expect(try fixture.grid.hoveredHeading == nil)

        try fixture.click(1)
        #expect(try fixture.grid.sort == TableSort(column: 1))
        #expect(fixture.doc.accessibilityMetadata(for: fixture.doc.items[0]).label == "Table, sorted by Time, ascending")
        let names = fixture.doc.rowAccessibilityActions(at: 0).map(\.name)
        #expect(names.starts(with: ["Sort by Build, ascending", "Sort by Time, descending", "Sort by Notes, ascending"]))
        // Each mark is inside the grid and clear of every heading's words.
        let grid = try fixture.grid
        for column in 0..<3 {
            let mark = try #require(grid.sortMarkFrame(ofColumn: column))
            #expect(grid.bounds.contains(mark))
            for (index, cell) in grid.cells[0].enumerated() {
                let x = TableGridView.leadingInset + grid.columnWidths.prefix(index).reduce(0, +) + TableMetrics.columnGap * CGFloat(index)
                #expect(!mark.intersects(cell.firstLine.offsetBy(dx: x, dy: 0)), "\(column) over \(index)")
            }
        }
    }

    @Test func thePinnedHeadingSortsToo() throws {
        let rows = (0..<60).map { "| row \($0) | \($0 * 7 % 60) |" }.joined(separator: "\n")
        let fixture = try Fixture("| Name | Size |\n|---|---|\n\(rows)")
        fixture.doc.scroll(CGPoint(x: 0, y: 600))
        fixture.doc.pinTableHeaders()
        let top = fixture.doc.visibleRect.minY
        let point = try CGPoint(x: fixture.heading(1).x, y: fixture.doc.unobscuredVisibleRect(in: fixture.scroll).minY + 8)
        try fixture.send(.leftMouseDown, point)
        try fixture.send(.leftMouseUp, point)
        #expect(try fixture.grid.sort == TableSort(column: 1))
        #expect(fixture.doc.visibleRect.minY == top)
    }

    /// A row that streams in lands among the others, so a selection's places no longer hold.
    @Test func aRowArrivingInASortedTableDropsTheSelection() throws {
        func table(_ rows: String...) throws -> TranscriptItem {
            let text = (["| A | B |", "|---|---|"] + rows).joined(separator: "\n")
            guard case .table(let parsed)? = TranscriptMarkdown.parseBlocks(text).first else { throw CancellationError() }
            return TranscriptItem(id: "t", payload: .table(parsed))
        }
        let fixture = try Fixture("| A | B |\n|---|---|\n| m | 1 |\n| z | 2 |")
        try fixture.click(0)
        let cell = NSRange(location: 4, length: 1)
        fixture.doc.textSelection.select(TranscriptSelection(
            anchor: .init(itemIndex: 0, utf16Offset: cell.location), focus: .init(itemIndex: 0, utf16Offset: NSMaxRange(cell))))
        #expect(fixture.doc.selectedPlainText() == "m")
        // One that lands last changes nothing before it.
        fixture.doc.upsertItem(try table("| m | 1 |", "| z | 2 |", "| zz | 3 |"))
        #expect(fixture.doc.selectedPlainText() == "m")
        fixture.doc.upsertItem(try table("| m | 1 |", "| z | 2 |", "| zz | 3 |", "| a | 4 |"))
        #expect(fixture.doc.selectedPlainText().isEmpty)
        #expect(try fixture.names == ["a", "m", "z", "zz"])
    }

    @Test func aClickBesideAClippedTableSortsNothing() throws {
        let words = String(repeating: "wide", count: 12)
        let fixture = try Fixture("| \(words)1 | \(words)2 | \(words)3 | \(words)4 |\n|---|---|---|---|\n| a | b | c | d |\n| e | f | g | h |", width: 420)
        let view = try fixture.view
        #expect(try fixture.grid.frame.width > view.scrollView.frame.width)
        #expect(view.heading(at: CGPoint(x: view.scrollView.frame.maxX - 4, y: 8)) != nil)
        #expect(view.heading(at: CGPoint(x: view.scrollView.frame.maxX + 4, y: 8)) == nil)
    }

    @Test func aTableOfOneRowHasNothingToSort() throws {
        let fixture = try Fixture("| A | B |\n|---|---|\n| 1 | 2 |")
        try fixture.click(0)
        #expect(try fixture.grid.sort == nil && fixture.doc.tableSorts.isEmpty)
        #expect(!fixture.doc.rowAccessibilityActions(at: 0).contains { $0.name.hasPrefix("Sort") })
    }
}
