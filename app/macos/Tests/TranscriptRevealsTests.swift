import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import Pcode

/// What types out, how, and what each frame shows, over rows that are only numbers.
struct TranscriptRevealsTests {
    private typealias Reveals = TranscriptReveals

    /// Rows 100 points tall, one under another, named by their number.
    private static func span(_ id: String) -> Reveals.RowSpan? {
        Int(id).map { .init(top: CGFloat($0) * 100, bottom: CGFloat($0) * 100 + 100) }
    }

    private static func prose(_ id: String, _ text: String = "Some words") -> TranscriptItem {
        TranscriptItem(id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil))
    }

    private static func code(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: .codeBlock(language: nil, code: "make", fullCopyCode: "make", showHeader: true, groupID: nil))
    }

    private static func reveals(_ pace: StreamingPaceMode = .typed) -> Reveals {
        let reveals = Reveals()
        reveals.paceMode = pace
        return reveals
    }

    private static func frame(
        _ reveals: Reveals, in window: Reveals.Window = .init(top: 0, bottom: 1000), dt: TimeInterval = 1.0 / 120,
        cap: CGFloat? = nil
    ) -> Reveals.Frame {
        reveals.advance(by: dt, in: window, span: span, cap: { _ in cap })
    }

    @Test @MainActor func thinkingKeepsItsFrontierAcrossDeltasAndReleasesTheAnswer() throws {
        let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .white, foreground: .black))
        scroll.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll
        defer { window.contentView = nil }
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.setPaneActive(true)
        doc.showThinking = true
        doc.reveals.paceMode = .typed
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
        // A retried request can start thinking before the previous text gets a Message.
        reducer.apply(.textDelta("A draft with a final word"), reveal: true)
        reducer.apply(.thinkingDelta("Checking the first part"), reveal: true)
        #expect(doc.liveTurn.message == nil)
        #expect(doc.items.contains { $0.kind == .prose && $0.plainText.contains("final word") })
        let id = try #require(doc.items.first(where: \.isStreamingThought)?.id)
        let card = try #require(doc.subviews.compactMap { $0 as? ThinkingCardView }.first)
        #expect(card.primaryTextView?.inkSweepFrontier != nil)
        for _ in 0..<180 { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
        let shown = try #require(doc.reveals.progress(of: id))
        #expect(shown > 0)
        reducer.apply(.thinkingDelta(" and the rest of the sentence."), reveal: true)
        #expect(doc.reveals.progress(of: id) == shown)
        for _ in 0..<60 { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
        #expect((doc.reveals.progress(of: id) ?? 0) > shown)
        reducer.apply(.thinking(text: "", elapsedSeconds: nil), reveal: true)
        #expect(doc.reveals.state(of: id) == nil)
        #expect(card.primaryTextView?.inkSweepFrontier == nil)
    }

    @Test func thoughtTitlesAndOtherPaceModesDoNotType() {
        let body = TranscriptItem(id: "0", payload: .thinking(.init(text: "A thought", isStreaming: true)))
        let title = TranscriptItem(id: "1", payload: .thinking(.init(text: "**A title**", isStreaming: true)))
        let typed = Self.reveals()
        #expect(typed.start(title, estimatedHeight: 40))
        #expect(typed.state(of: "1")?.style == .curtain)
        let rows = Self.reveals(.rows)
        #expect(rows.start(body, estimatedHeight: 40))
        #expect(rows.state(of: "0")?.style == .curtain)
        #expect(!Self.reveals(.off).start(body, estimatedHeight: 40))
    }

    // MARK: Pace and look

    @Test func thePaceDecidesHowARowIsUncovered() {
        let typed = Self.reveals(.typed)
        #expect(typed.start(Self.prose("0"), estimatedHeight: 40))
        #expect(typed.start(Self.code("1"), estimatedHeight: 40))
        #expect(typed.state(of: "0")?.style == .inkSweep)
        #expect(typed.state(of: "1")?.style == .curtain)
        let rows = Self.reveals(.rows)
        #expect(rows.start(Self.prose("0"), estimatedHeight: 40))
        #expect(rows.state(of: "0")?.style == .curtain)
        let off = Self.reveals(.off)
        #expect(!off.start(Self.prose("0"), estimatedHeight: 40))
        #expect(!off.isActive)
    }

    @Test(arguments: [
        ("![Page](/tmp/a.png)", true), ("![One](/tmp/a.png)\n![Two](/tmp/b.mp4)", true), ("![Page][shot]", true),
        ("![Page](/tmp/a.png) and a note (here)", false), ("Look: ![Page](/tmp/a.png)", false),
        ("[![Page](/tmp/a.png)](https://example.org)", false), ("![Web](https://example.org/a.png)", false),
        ("- ![Page](/tmp/a.png)", false), ("Words", false),
    ])
    func onlyMediaIsMedia(markdown: String, expected: Bool) {
        #expect(MarkdownImage.isOnlyMedia(markdown, referenceDefinitions: "[shot]: /tmp/a.png") == expected)
    }

    @Test(arguments: [StreamingPaceMode.typed, .rows])
    func mediaWaitsItsTurnAndUncoversFasterThanCode(pace: StreamingPaceMode) throws {
        // One frame's progress of a row alone in the queue.
        func step(_ row: TranscriptItem) throws -> CGFloat {
            let reveals = Self.reveals(pace)
            #expect(reveals.start(row, estimatedHeight: 200))
            #expect(reveals.state(of: "0")?.style == .curtain)
            _ = Self.frame(reveals)
            return try #require(reveals.progress(of: "0"))
        }
        let picture = "![Page](/tmp/a.png)"
        #expect(try step(Self.prose("0", picture)) > step(Self.code("0")) * 2.5)

        let reveals = Self.reveals(pace)
        _ = reveals.start(Self.prose("0"), estimatedHeight: 40)
        _ = reveals.start(Self.prose("1", picture), estimatedHeight: 200)
        _ = Self.frame(reveals)
        #expect(reveals.progress(of: "0") ?? 0 > 0)
        #expect(reveals.progress(of: "1") == 0)
    }

    @Test func aNewLookIsDrawnOnceAndReadableWhileItIs() {
        let reveals = Self.reveals()
        var drawn: [RevealEffect] = []
        reveals.onLookChange = { [unowned reveals] in drawn.append(reveals.look.effect) }
        reveals.look = .init(effect: .blurRiseTint, params: .init(), appliesToBlocks: true)
        #expect(drawn == [.blurRiseTint])
        #expect(reveals.look.blockEffect == .blurRiseTint)
        // Nothing sweeping looks different for this one.
        reveals.look.appliesToBlocks = false
        #expect(drawn.count == 1)
        #expect(reveals.look.blockEffect == .feather)
    }

    @Test func textReadBeforeLeavingDoesNotFadeInAgain() throws {
        let reveals = Self.reveals()
        _ = reveals.start(Self.prose("0"), estimatedHeight: 0, isOpen: true, alreadyShown: 300)
        #expect(try #require(reveals.progress(of: "0")) > 300)
    }

    // MARK: Frames

    @Test func rowsUncoverInOrderAndOnlyInSight() throws {
        let reveals = Self.reveals(.rows)
        for id in ["1", "2", "7"] { _ = reveals.start(Self.prose(id), estimatedHeight: 100) }
        let window = Reveals.Window(top: 0, bottom: 500)
        #expect(Self.frame(reveals, in: window).updates.map(\.itemID) == ["1"])
        #expect(reveals.progress(of: "2") == 0)
        for _ in 0..<200 { _ = Self.frame(reveals, in: window) }
        #expect(reveals.pendingCount == 1)
        #expect(!Self.frame(reveals, in: window).madeProgress)
        #expect(!reveals.hasRow(in: window, span: Self.span))
        #expect(reveals.hasRow(in: .init(top: 300, bottom: 800), span: Self.span))
    }

    @Test func rowsPassedOrGoneShowAtOnce() {
        let reveals = Self.reveals(.rows)
        for id in ["1", "gone", "5"] { _ = reveals.start(Self.prose(id), estimatedHeight: 100) }
        let frame = Self.frame(reveals, in: .init(top: 200, bottom: 900))
        #expect(frame.passed.map(\.itemID) == ["1", "gone"])
        #expect(frame.passed.allSatisfy { $0.frontier == nil && $0.curtainProgress == nil })
        #expect(frame.updates.map(\.itemID) == ["5"])
    }

    @Test func aRowNeverGetsAheadOfTheFold() {
        let reveals = Self.reveals(.rows)
        _ = reveals.start(Self.prose("0"), estimatedHeight: 100)
        for _ in 0..<200 { _ = Self.frame(reveals, cap: 30) }
        #expect(reveals.progress(of: "0") == 30)
        #expect(!Self.frame(reveals, cap: 30).madeProgress)
    }

    @Test func anOpenRowWaitsForTextAndRunsOnOnceItIsAllThere() {
        let reveals = Self.reveals()
        _ = reveals.start(Self.prose("0"), estimatedHeight: 40, isOpen: true)
        reveals.measured("0", extent: 200)
        for _ in 0..<600 { _ = Self.frame(reveals) }
        #expect(!Self.frame(reveals).madeProgress)
        // Waiting isn't a stall, so resting leaves its soft edge where it is.
        let rest = reveals.rest(in: .init(top: 0, bottom: 1000), span: Self.span, cap: { _ in nil })
        #expect(rest.finished.isEmpty && rest.stalled.isEmpty)
        #expect(reveals.isActive)
        reveals.textFinished("0")
        for _ in 0..<100 { _ = Self.frame(reveals) }
        #expect(!reveals.isActive)
    }

    // MARK: Resting

    @Test func restingFinishesWhatIsInSightAndLeavesTheRest() {
        let window = Reveals.Window(top: 0, bottom: 500)
        let reveals = Self.reveals(.rows)
        for id in ["1", "2", "9"] { _ = reveals.start(Self.prose(id), estimatedHeight: 100) }
        _ = Self.frame(reveals, in: window)
        let held = reveals.progress(of: "1")
        // The first is held at the fold; the second should still have been moving.
        let rest = reveals.rest(in: window, span: Self.span, cap: { $0.itemID == "1" ? held : nil })
        #expect(rest.finished.map(\.itemID) == ["1", "2"])
        #expect(rest.stalled.map(\.itemID) == ["2"])
        #expect(reveals.pendingCount == 1 && reveals.state(of: "9") != nil)
    }

    @Test func aWindowKnowsWhichRowsItShows() {
        let window = Reveals.Window(top: 100, bottom: 300)
        #expect(!window.shows(Self.span("0")) && window.isPast(Self.span("0")))
        #expect(window.shows(Self.span("1")) && window.shows(Self.span("2")))
        #expect(!window.shows(Self.span("3")) && !window.reaches(Self.span("3")))
        // Two points of a row at the bottom edge is not yet in sight.
        let peeking = Reveals.RowSpan(top: 298.5, bottom: 400)
        #expect(!window.reaches(peeking))
        #expect(window.shows(nil) && window.reaches(nil) && window.isPast(nil))
    }
}
