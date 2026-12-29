import Testing
import UIKit

@testable import PcodeMobile

@MainActor
struct TranscriptRenderingTests {
    @Test func incrementalMatchesFullStreamingParseThroughReplacementsAndSplitLines() {
        let stream = AnswerStream()
        for source in [
            "# A\n\nCafé 👩🏽‍💻\n\nMore **bold** text.\n\n![Photo](/tmp/a.png)\n\nOK",
            "First\r\n\r\n- one\r\n\r\n  continued\r\n- two\r\n\r\nText\r\n\r\nEnd",
            "One\n\n```swift\nlet x = 1\n\nlet y = 2\n```\n\nAnother paragraph",
            "| Name | N |\n| --- | --- |\n| a | 1 |\n\n> [!TIP]\n> A\n> B\n\nEnd",
            "Replaced\n\nagain", "Replaced\n\nnew", ""
        ] {
            var partial = ""
            for scalar in source.unicodeScalars {
                partial.unicodeScalars.append(scalar)
                #expect(stream.blocks(for: partial) == MarkdownBlock.parse(partial, isStreaming: true))
            }
            #expect(stream.blocks(for: source) == MarkdownBlock.parse(source, isStreaming: true))
        }
    }

    @Test func settledParagraphsLeaveTheParseWindow() {
        let settler = MarkdownSettler()
        for n in 1...100 {
            #expect(settler.append("Paragraph \(n).\n\n") == [.text("Paragraph \(n).")])
        }
        #expect(settler.streamingParseBytes == settler.fullMarkdown.utf8.count)
        #expect(settler.unsettledTail.isEmpty)
    }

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

    @Test func revealOnlyMasksAppendedTextAndStopsOnReplacementOrCompletion() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 240, height: 120))
        window.addSubview(view)
        let coordinator = TranscriptText.Coordinator()
        defer { coordinator.reveal?.stop() }
        func apply(_ text: String, growing: Bool = true) {
            coordinator.apply(NSAttributedString(string: text), to: view, reveal: growing)
        }
        apply("Some history")
        #expect(view.layer.mask == nil)
        apply("Some history and more")
        #expect(view.layer.mask != nil)
        apply("A replacement")
        #expect(view.layer.mask == nil)
        apply("A replacement and more")
        #expect(view.layer.mask != nil)
        apply("A replacement and more", growing: false)
        #expect(view.layer.mask == nil)
    }

    @Test func aTextIsLaidOutOncePerWidthUntilItChanges() {
        final class Counting: UITextView {
            var fits = 0
            override func sizeThatFits(_ size: CGSize) -> CGSize { fits += 1; return super.sizeThatFits(size) }
        }
        let coordinator = TranscriptText.Coordinator(), view = Counting()
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        func set(_ text: String) {
            coordinator.apply(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 17)]), to: view)
        }
        set("Some words that take more than one line at the width of a phone, and then some more.")
        let wrapped = coordinator.size(of: view, proposed: 200)
        #expect(wrapped.width == 200 && wrapped.height > 60)
        let once = view.fits
        #expect(coordinator.size(of: view, proposed: 200) == wrapped && view.fits == once)
        // What a stack asks to see how far it gives: no layout, and never narrower than nothing.
        #expect(coordinator.size(of: view, proposed: 0).width == 0 && view.fits == once)
        #expect(coordinator.size(of: view, proposed: .infinity).width > 200 && view.fits == once)
        set("Short")
        #expect(coordinator.size(of: view, proposed: 200).height < wrapped.height && view.fits > once)
    }

    @Test func naturalWidthTracksTextAndTypographyWithoutResettingSelection() {
        let coordinator = TranscriptText.Coordinator()
        let view = UITextView()
        func measure(_ text: String, size: CGFloat) -> CGFloat {
            coordinator.apply(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: size)]), to: view)
            return coordinator.naturalSize(of: view).width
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
