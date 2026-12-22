import AppKit
import Testing
@testable import Pcode

@Suite(.serialized) struct PCodeStreamingDraftTests {
    // MARK: - What can be shown early

    @Test(arguments: [
        ("The quick brown fo", "The quick brown"),
        ("Some **bold te", "Some"),
        ("Some **bold text** and mo", "Some **bold text** and"),
        ("Call `make te", "Call"),
        ("Call `make test` no", "Call `make test`"),
        ("See [the docs](https://exa", "See"),
        ("See [the docs](https://a.b/c_(d)) fo", "See [the docs](https://a.b/c_(d))"),
        ("Keep snake_case_names whole he", "Keep snake_case_names whole"),
        ("If a < b then st", "If a < b then"),
        ("First line\nsecond li", "First line\nsecond"),
        ("- one\n- two thr", "- one\n- two"),
        ("- one\n  - nested it", "- one\n  - nested"),
        ("1. one\n2. tw", "1. one"),
        ("1. one\n2", "1. one"),
        ("- [ ] write te", "- [ ] write"),
        ("- one\n\n  more te", "- one\n\n  more"),
    ])
    func draftStopsAtTheLastCertainWord(tail: String, expected: String) {
        #expect(PCodeMarkdownDraft.stablePrefix(of: tail) == expected)
    }

    @Test(arguments: [
        "", "Word", "# Heading te", "> quote te", "| a | b |\n", "```swift\nlet a = 1\n", "    code te",
        "<div> te", "---\n", "- ", "- [ ] ", "[ref]: https://a.b te", "**still open te", "12. ",
    ])
    func uncertainBlocksWaitToSettle(tail: String) {
        #expect(PCodeMarkdownDraft.stablePrefix(of: tail) == nil)
    }

    @Test(arguments: [
        "Para\n- item te", "Para\n```\ncode te", "Para\n# Heading te", "Para\n\nNext te", "Para\n---\n",
    ])
    func draftNeverRunsIntoTheNextBlock(tail: String) {
        #expect(PCodeMarkdownDraft.stablePrefix(of: tail) == "Para")
    }

    /// Every draft must be the start of the block it settles as, or settling would take back
    /// or rewrite text the reader has already seen.
    @Test func everyDraftIsThePrefixOfTheBlockItSettlesAs() {
        let samples = [
            "Intro with **bold**, `code` and a [link](https://a.b).\n\n## Heading\nText right after.\n\n- a\n- b\n  - c\n\nEnd.\n",
            "1. First\n\n   Still first.\n2. Second\n   ```sh\n   make test\n   ```\n3. Third item\n\nAfter the list.\n",
            "| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter table.\n\n> A quote\n> goes on\n\n```swift\nlet a = 1\n```\n\nDone with *it*.\n",
            "- one\n- two\n\n* other marker\n* again\n\n***\n\nLast ~~struck~~ words and 2*3*4.\n",
        ]
        for sample in samples {
            let settler = PCodeMarkdownSettler()
            var draft: String?
            var drafts = 0
            func settle(_ blocks: [PCodeMarkdownBlock]) {
                guard let first = blocks.first, let shown = draft else { return }
                draft = nil
                guard case .prose = first else {
                    Issue.record("\(shown.debugDescription) settled as another kind of block")
                    return
                }
                // A list with code inside settles as several rows, so compare across them.
                let settled = blocks.map { block -> String in
                    if case .prose(let markdown, _, _, _) = block { return markdown }
                    return ""
                }.joined().filter { !$0.isWhitespace }
                #expect(settled.hasPrefix(shown.filter { !$0.isWhitespace }), "\(shown.debugDescription) vs \(settled)")
            }
            for character in sample {
                settle(settler.append(String(character)))
                guard let next = PCodeMarkdownDraft.stablePrefix(of: settler.unsettledTail) else { continue }
                if let shown = draft { #expect(next.hasPrefix(shown) || shown.hasPrefix(next)) }
                if next.utf8.count > (draft?.utf8.count ?? 0) {
                    draft = next
                    drafts += 1
                }
            }
            settle(settler.finish())
            #expect(draft == nil)
            #expect(drafts >= 5)
        }
    }

    @Test func countsRowsTheDraftAlreadyShowed() {
        let list = PCodeTranscriptMarkdown.parseBlocks("1. First\n2. Second\n   ```sh\n   make\n   ```\n3. Third\n")
        #expect(list.count > 2)
        #expect(PCodeMarkdownDraft.countShown(of: list, draft: "1. First\n2. Second") == 2)
        #expect(PCodeMarkdownDraft.countShown(of: list, draft: "1. First") == 1)
        #expect(PCodeMarkdownDraft.countShown(of: list, draft: nil) == 0)
    }

    // MARK: - The drafted row

    @MainActor private static func liveDoc() -> (PCodeTranscriptScrollView, PCodeTranscriptDocumentView, NSWindow) {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let view = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let doc = view.transcriptDocumentView
        doc.paceMode = .typed
        doc.minimumDraftInterval = 0
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "answer")
        return (view, doc, window)
    }

    @MainActor private static func prose(_ doc: PCodeTranscriptDocumentView) -> [String] {
        doc.items.compactMap {
            if case .prose(let markdown, _, _, _, _, _) = $0.payload { return markdown.trimmingCharacters(in: .whitespacesAndNewlines) }
            return nil
        }
    }

    @Test @MainActor func openParagraphShowsBeforeItSettlesAndKeepsOneRow() {
        let (_, doc, window) = Self.liveDoc()
        defer { window.contentView = nil }
        doc.appendStreamingDelta("The answer is being ")
        #expect(Self.prose(doc) == ["The answer is being"])
        let id = doc.items.last?.id
        doc.appendStreamingDelta("written now, word by wo")
        #expect(Self.prose(doc) == ["The answer is being written now, word by"])
        doc.appendStreamingDelta("rd.\n\nNext one ")
        #expect(Self.prose(doc) == ["The answer is being written now, word by word.", "Next one"])
        #expect(doc.items.dropLast().last?.id == id)
        doc.finishStreamingTurn(status: .complete)
        #expect(Self.prose(doc) == ["The answer is being written now, word by word.", "Next one"])
        #expect(Set(doc.items.map(\.id)).count == doc.items.count)
    }

    @Test @MainActor func draftWaitsAtItsLastWordAndFinishesOnceSettled() throws {
        let (_, doc, window) = Self.liveDoc()
        defer { window.contentView = nil }
        doc.appendStreamingDelta("A few words so far ")
        let id = try #require(doc.items.last?.id)
        for _ in 0..<240 { doc.stepDisplayLinkForTesting(dt: 1.0 / 120) }
        let held = try #require(doc.revealProgressForTesting(itemID: id))
        #expect(held > 0)
        // Idle while the model thinks, without giving up the soft edge.
        #expect(!doc.isDisplayLinkRunningForTesting)

        doc.appendStreamingDelta("and then some more ")
        #expect(doc.isDisplayLinkRunningForTesting)
        for _ in 0..<240 { doc.stepDisplayLinkForTesting(dt: 1.0 / 120) }
        #expect(try #require(doc.revealProgressForTesting(itemID: id)) > held)

        doc.appendStreamingDelta("text.\n\n")
        for _ in 0..<240 { doc.stepDisplayLinkForTesting(dt: 1.0 / 120) }
        #expect(doc.revealProgressForTesting(itemID: id) == nil)
    }

    @Test @MainActor func draftThatBecomesATableIsReplacedInPlace() {
        let (_, doc, window) = Self.liveDoc()
        defer { window.contentView = nil }
        doc.appendStreamingDelta("Name and | Value\n")
        #expect(!Self.prose(doc).isEmpty)
        doc.appendStreamingDelta("--- | ---\none | two\n\n")
        #expect(Self.prose(doc).isEmpty)
        #expect(doc.items.last?.kind == .table)
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.items.filter { $0.kind == .table }.count == 1)
    }

    @Test @MainActor func rowPacingAndUnrevealedReplaysDoNotDraft() {
        let (_, doc, window) = Self.liveDoc()
        defer { window.contentView = nil }
        doc.appendStreamingDelta("Replayed text without an end ", reveal: false)
        #expect(Self.prose(doc).isEmpty)
        doc.paceMode = .rows
        doc.appendStreamingDelta("and more ")
        #expect(Self.prose(doc).isEmpty)
    }

    /// Growing a drafted row never moves a line already on screen up or down within it, and
    /// the row above stays put.
    @Test @MainActor func growingDraftOnlyExtendsDownward() throws {
        let (_, doc, window) = Self.liveDoc()
        defer { window.contentView = nil }
        doc.appendStreamingDelta("Settled first.\n\n")
        doc.appendStreamingDelta("Starting ")
        let row = try #require(doc.items.indices.last)
        let top = doc.layoutEngine.entries[row].yOffset
        var height = doc.layoutEngine.entries[row].height
        for i in 0..<120 {
            doc.appendStreamingDelta("word\(i) ")
            #expect(doc.layoutEngine.entries[row].yOffset == top)
            #expect(doc.layoutEngine.entries[row].height >= height)
            height = doc.layoutEngine.entries[row].height
        }
        let grown = height
        doc.appendStreamingDelta("end.\n\n")
        #expect(doc.layoutEngine.entries[row].height >= grown)
    }

    // MARK: - Glide

    /// Lines arriving at a steady rhythm scroll as one motion instead of a dash and a stop each.
    @Test func glideKeepsMovingBetweenSteadyArrivals() {
        var glide = PCodeSmoothScrollGlide()
        var slowest = CGFloat.infinity
        for frame in 0..<600 {
            if frame % 48 == 0 { glide.addOffset(20, at: Double(frame) / 120) }
            _ = glide.step(dt: 1.0 / 120)
            // Once the rhythm is known.
            if frame > 150 { slowest = min(slowest, glide.velocity) }
        }
        #expect(slowest > 15)
        #expect(glide.remainingOffset < 60)
    }

    @Test func glideCatchesUpFastAndLandsSoftly() {
        var glide = PCodeSmoothScrollGlide()
        glide.addOffset(1000)
        var frames = 0
        var last: CGFloat = 0
        while glide.isActive, frames < 1200 {
            last = glide.velocity
            _ = glide.step(dt: 1.0 / 120)
            frames += 1
        }
        #expect(Double(frames) / 120 < 3.8)
        #expect(last < 90)
    }
}
