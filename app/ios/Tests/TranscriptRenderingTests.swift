import Testing
import UIKit

@testable import PcodeMobile

@MainActor
struct TranscriptRenderingTests {
    @Test func appendingTextOnlyInvalidatesTheGrowingBlock() {
        func rendered(_ text: String, streaming: Bool = true) -> [RenderedBlock] {
            let blocks = MarkdownBlock.parse(text, isStreaming: streaming)
            return blocks.enumerated().map { index, block in
                RenderedBlock(block: block, isFirst: index == 0, isGrowing: streaming && index == blocks.count - 1)
            }
        }
        let start = "# Title\n\nSome **bold** text.\n\nMore"
        let before = rendered(start)
        let after = rendered(start + " words")
        #expect(before.count == 3)
        #expect(before.dropLast() == after.dropLast())
        #expect(before.last != after.last)
        #expect(after.last != rendered(start + " words", streaming: false).last)
    }

    @Test func naturalWidthTracksTextAndTypographyWithoutResettingSelection() {
        let coordinator = TranscriptText.Coordinator()
        let view = UITextView()
        func measure(_ text: String, size: CGFloat) -> CGFloat {
            coordinator.apply(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: size)]), to: view)
            return coordinator.idealWidth(of: view)
        }
        let initial = measure("Hello", size: 14)
        view.selectedRange = NSRange(location: 0, length: 3)
        #expect(measure("Hello", size: 14) == initial)
        #expect(view.selectedRange.length == 3)
        let larger = measure("Hello", size: 24)
        #expect(larger > initial)
        #expect(measure("Hello again", size: 24) > larger)
    }
}
