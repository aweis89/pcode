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

    /// Texts one under the other, as an answer's blocks are, in a window of their own.
    @MainActor private struct Page {
        let window: UIWindow
        let reveal = AnswerReveal()
        let texts: [(view: UITextView, coordinator: TranscriptText.Coordinator)]

        init(texts count: Int) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            texts = (0..<count).map { index in
                let view = UITextView(frame: CGRect(x: 0, y: 100 + 100 * CGFloat(index), width: 240, height: 90))
                view.isScrollEnabled = false
                return (view, TranscriptText.Coordinator())
            }
            for text in texts { window.addSubview(text.view) }
            // UIKit says nothing of the lines of a text that isn't on screen.
            window.isHidden = false
        }

        @MainActor func set(_ text: String, at index: Int = 0) {
            texts[index].coordinator.apply(NSAttributedString(string: text), to: texts[index].view, reveal: reveal)
        }

        @MainActor func isCovered(_ index: Int = 0) -> Bool { texts[index].view.layer.mask != nil }
    }

    private func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<300 where !isDone() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isDone())
    }

    /// A thought's first line starts after its label, and a short one still takes one line.
    @Test func anIndentedLineGetsTheWidthItNeeds() {
        func size(indent: CGFloat) -> CGSize {
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = indent
            let view = UITextView()
            view.isScrollEnabled = false
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.attributedText = NSAttributedString(
                string: "Next I’ll write it", attributes: [.font: UIFont.systemFont(ofSize: 13), .paragraphStyle: style])
            return TranscriptText.Coordinator().size(of: view, proposed: 400)
        }
        let plain = size(indent: 0), indented = size(indent: 70)
        #expect(indented.width == plain.width + 70)
        #expect(indented.height == plain.height)
    }

    @Test func onlyWhatComesInIsWrittenOut() async throws {
        let page = try Page(texts: 1)
        page.set("Some history")
        #expect(!page.isCovered())
        page.reveal.isLive = true
        page.set("Some history and more")
        #expect(page.isCovered())
        let start = ContinuousClock.now
        // Also with no end to the answer: text that pauses loses its soft edge.
        try await until { !page.isCovered() }
        #expect(start.duration(to: .now) > .milliseconds(300))
        #expect(!page.reveal.isActive)
        // The stars of an unfinished `**bold` go: nothing new, so nothing is hidden again.
        page.set("Some history and mo")
        #expect(!page.isCovered())
        page.set("Some history and more words")
        #expect(page.isCovered())
        page.reveal.stop()
        #expect(!page.isCovered())
    }

    @Test func blocksAreWrittenOutInReadingOrder() async throws {
        let page = try Page(texts: 2)
        page.reveal.isLive = true
        let marker = UIView(frame: CGRect(x: -20, y: 195, width: 10, height: 10))
        page.window.addSubview(marker)
        var coveredAtMarker: [Bool]?
        // Made in another order than they are read.
        page.set("The second paragraph", at: 1)
        page.reveal.wait(for: marker) { coveredAtMarker = [page.isCovered(0), page.isCovered(1)] }
        page.set(String(repeating: "The first paragraph. ", count: 6), at: 0)
        #expect(page.isCovered(0) && page.isCovered(1))
        try await until { coveredAtMarker != nil }
        #expect(coveredAtMarker == [false, true])
        page.reveal.finishText()
        try await until { !page.isCovered(1) }
        #expect(!page.reveal.isActive)
    }

    @Test func whatIsFarBelowTheScreenIsNotHeldBack() async throws {
        let page = try Page(texts: 1)
        page.reveal.isLive = true
        page.texts[0].view.frame.origin.y = page.window.bounds.height + 1000
        page.set("Out of sight")
        #expect(page.isCovered())
        try await until { !page.isCovered() }
    }

    @Test func textOpenedAboveDoesNotWaitForWhatIsBelowTheFold() async throws {
        let page = try Page(texts: 2)
        page.set("let a = 1", at: 0)
        page.reveal.isLive = true
        page.texts[1].view.frame.origin.y = page.window.bounds.height + 50
        page.set("Below the fold", at: 1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(page.isCovered(1))
        page.set("let a = 1, b = 2, c = 3", at: 0)
        try await until { !page.isCovered(0) }
        #expect(page.isCovered(1))
        page.reveal.stop()
    }

    @Test func textFromRightToLeftIsNeverCovered() throws {
        let page = try Page(texts: 1)
        page.set("שלום", at: 0)
        page.reveal.isLive = true
        page.set("שלום עולם", at: 0)
        #expect(!page.isCovered())
    }

    @Test func aDisplayLinkEndsWithItsOwner() async throws {
        final class Owner { var ticks = 0 }
        var owner: Owner? = Owner()
        weak var target: DisplayTarget?
        do {
            let made = DisplayTarget(try #require(owner)) { owner, _ in owner.ticks += 1 }
            target = made
            CADisplayLink(target: made, selector: #selector(DisplayTarget.tick)).add(to: .main, forMode: .common)
        }
        try await until { owner?.ticks ?? 0 > 0 }
        owner = nil
        try await until { target == nil }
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
