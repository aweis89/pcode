import CoreGraphics
import Foundation
import Testing
@testable import Pcode

/// Which rows stay taller than their content, over rows that are only heights.
struct PCodeShrinkHoldsTests {
    /// A prompt, a command, an answer and a second answer, 100 points each and all measured.
    private struct Page {
        var rows: [PCodeTranscriptItem] = [
            .init(id: "prompt", kind: .prompt, plainText: "Do it"),
            .init(id: "command", kind: .tool, plainText: "make"),
            .init(id: "answer", kind: .prose, plainText: "Done"),
            .init(id: "more", kind: .prose, plainText: "And more"),
        ]
        var engine = PCodeTranscriptLayoutEngine()
        var top: CGFloat = 0
        var height: CGFloat = 1000

        init() {
            for row in rows { engine.append(id: row.id, height: 100, spacingAfter: 0, measured: true) }
        }

        func measure(_ index: Int, _ measured: CGFloat, _ holds: PCodeShrinkHolds) -> Bool {
            holds.holds(
                index, measured: measured, rows: rows, entries: engine.entries, viewportTop: top,
                viewportHeight: height)
        }

        func release(_ holds: PCodeShrinkHolds) -> [Int] {
            holds.release(
                rows: rows, entries: engine.entries, index: { id in rows.firstIndex { $0.id == id } },
                viewportTop: top, viewportHeight: height)
        }

        func bottom(of index: Int) -> CGFloat { engine.entries[index].yOffset + engine.entries[index].height }
    }

    @Test func aCommandOverVisibleAnswerTextKeepsItsHeight() {
        let page = Page(), holds = PCodeShrinkHolds()
        #expect(page.measure(1, 40, holds))
        #expect(holds.isHolding("command") && !holds.isEmpty)
        // Held, it stays held while there is something to protect.
        #expect(page.release(holds).isEmpty)
        #expect(page.measure(1, 40, holds))
    }

    @Test func onlyAShrinkThatWouldPullTheAnswerUpIsHeld() {
        let holds = PCodeShrinkHolds()
        var page = Page()
        #expect(!page.measure(1, 130, holds)) // grew
        #expect(!page.measure(1, 99.6, holds)) // within rounding
        #expect(!page.measure(2, 40, holds)) // answer text itself, which never settles
        #expect(!page.measure(3, 40, holds)) // nothing below
        page.height = 0
        #expect(!page.measure(1, 40, holds))
        page.height = page.engine.entries[2].yOffset
        #expect(!page.measure(1, 40, holds)) // the answer is below the window
        page.height = 1000
        page.top = page.bottom(of: 1)
        #expect(!page.measure(1, 40, holds)) // the command is above it
        page.top = 0
        page.engine.markUnmeasured(at: 1)
        #expect(!page.measure(1, 40, holds)) // only corrects an estimate
        #expect(holds.isEmpty)
    }

    @Test func theReadersOwnToggleShrinksOnce() {
        let page = Page(), holds = PCodeShrinkHolds()
        holds.readerResized("command")
        #expect(!page.measure(1, 40, holds))
        #expect(page.measure(1, 40, holds))
        // Collapsing a row that is being held lets it go too.
        holds.readerResized("command")
        #expect(!page.measure(1, 40, holds))
        #expect(!holds.isHolding("command"))
    }

    @Test func aHeldRowIsMeasuredAgainOnceItIsOutOfTheWay() {
        let holds = PCodeShrinkHolds()
        var page = Page()
        #expect(page.measure(1, 40, holds))
        page.top = page.bottom(of: 1)
        #expect(page.release(holds) == [1])
        #expect(holds.isEmpty)
        #expect(page.release(holds).isEmpty)
    }

    @Test func rowsThatLeaveAreForgotten() {
        let holds = PCodeShrinkHolds()
        var page = Page()
        #expect(page.measure(1, 40, holds))
        page.rows[1] = .init(id: "group", kind: .toolGroup, plainText: "1 tool")
        #expect(page.release(holds).isEmpty)
        #expect(holds.isEmpty)

        holds.readerResized("command")
        holds.rowsReplaced()
        #expect(Page().measure(1, 40, holds))
    }
}
