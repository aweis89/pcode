import AppKit
import Testing
@testable import Pcode

/// A session search's match: marked in its snippet, and unfolded, marked and scrolled to in
/// the transcript that opens on it.
@Suite(.serialized) struct PCodeSearchMatchTests {
    private static func marked(_ query: String, in text: String) -> [String] {
        PCodeSearchTerms(query: query).ranges(in: text).map { (text as NSString).substring(with: $0) }
    }

    @Test func wordsAreMarkedAsTheIndexMatchesThem() {
        #expect(Self.marked("lock", in: "Blocked: the Lock file, locked") == ["Lock", "lock"])
        // Titles also match inside a word.
        #expect(Self.marked("lock", in: "Blocked") == ["lock"])
        // The index splits a word at punctuation, so its parts can match apart.
        #expect(Self.marked("app-lock", in: "make app-lock") == ["app-lock"])
        #expect(Self.marked("app-lock", in: "the lock of the app") == ["lock", "app"])
        #expect(Self.marked("café naïve", in: "a naive cafe") == ["naive", "cafe"])
        // Words that overlap make one mark.
        #expect(Self.marked("dis discount", in: "discounts") == ["discount"])
        #expect(Self.marked("", in: "anything").isEmpty)
    }

    @Test func fillerWordsAreMarkedOnlyWhenNothingElseWasTyped() {
        #expect(Self.marked("fix the discount", in: "the fix for the discount") == ["fix", "discount"])
        #expect(Self.marked("the", in: "over the top") == ["the"])
    }

    private static func turn(_ id: String, prompt: String, note: String, answer: String) -> [PCodeTranscriptItem] {
        [
            PCodeTranscriptItem(
                id: "p\(id)", payload: .prompt(label: "", text: prompt, isSide: false), spacingAfter: 12,
                turnID: "run-\(id)"),
            prose("\(id)-note", note),
            tool("\(id)a", detail: "store.py"),
            tool("\(id)b", detail: "make zebra"),
            prose("\(id)-answer", answer, isAnswer: true),
        ]
    }

    private static func prose(_ id: String, _ text: String, isAnswer: Bool = false) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "\(id)-b0",
            payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: text, showCopyButton: isAnswer),
            spacingAfter: 10)
    }

    private static func tool(_ id: String, detail: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 10_000), name: "shell", detail: detail, failed: false,
                elapsedSeconds: 1, command: ""), isExpanded: false),
            spacingAfter: 5)
    }

    private static func match(_ query: String, run: String, role: PCodeSearchMatch.Role? = nil) -> PCodeSearchMatch {
        PCodeSearchMatch(turnID: run, role: role, terms: PCodeSearchTerms(query: query))
    }

    @Test func theRowHoldingMostOfTheQueryWinsThenTheSpeaker() {
        let rows = Self.turn("1", prompt: "Fix the discount", note: "The discount total is wrong", answer: "Discount fixed.")
        #expect(Self.match("discount total", run: "run-1", role: .user).bestRow(in: rows[...]) == 1)
        #expect(Self.match("discount", run: "run-1", role: .user).bestRow(in: rows[...]) == 0)
        #expect(Self.match("discount", run: "run-1", role: .assistant).bestRow(in: rows[...]) == 1)
        #expect(Self.match("zebra", run: "run-1").bestRow(in: rows[...]) == 3)
        #expect(Self.match("quokka", run: "run-1").bestRow(in: rows[...]) == nil)
    }

    @MainActor private static func document(height: CGFloat = 320) -> (PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scroll = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: height)
        let doc = scroll.transcriptDocumentView
        doc.groupTools = true
        doc.demoteNotes = false
        doc.foldsFinishedWork = true
        let filler = String(repeating: "Nothing to see in this paragraph. ", count: 60)
        doc.setItems(
            turn("1", prompt: "Why is it slow?", note: "The quokka lock is held.", answer: "Fixed. " + filler)
                + turn("2", prompt: "And now the quokka?", note: "Checking.", answer: "Done. " + filler),
            pinToBottom: true)
        return (scroll, doc)
    }

    @MainActor private static func isVisible(
        _ id: String, _ doc: PCodeTranscriptDocumentView, _ scroll: PCodeTranscriptScrollView
    ) throws -> Bool {
        let entry = doc.layoutEngine.entries[try #require(doc.indexOfItem(id: id))]
        let clip = scroll.contentView.bounds
        return entry.yOffset < clip.maxY && entry.yOffset + entry.height > clip.minY
    }

    @MainActor private static func markedRows(_ doc: PCodeTranscriptDocumentView) -> [String] {
        doc.items.map(\.id).filter { doc.mountedRow(forItemID: $0)?.primaryTextView?.markedTerms != nil }
    }

    @Test @MainActor func aMatchInFoldedWorkIsUnfoldedMarkedAndScrolledTo() throws {
        let (scroll, doc) = Self.document()
        scroll.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "1-note-b0") == nil)

        #expect(doc.revealSearchMatch(Self.match("quokka", run: "run-1", role: .assistant)))
        #expect(try Self.isVisible("1-note-b0", doc, scroll))
        #expect(Self.markedRows(doc).contains("1-note-b0"))
        // The other turn stays folded, and its own "quokka" is another match.
        #expect(doc.indexOfItem(id: "2-note-b0") == nil)
        #expect(!Self.markedRows(doc).contains("p2"))

        #expect(doc.revealSearchMatch(Self.match("zebra", run: "run-1", role: .tool)))
        #expect(try Self.isVisible("call-1b", doc, scroll))
        #expect(doc.revealSearchMatch(Self.match("quokka", run: "run-2", role: .user)))
        #expect(try Self.isVisible("p2", doc, scroll))
        #expect(Self.markedRows(doc) == Self.markedRows(doc).filter { !$0.hasPrefix("1-") })
        // A turn this transcript doesn't show (another branch) is left to the caller.
        #expect(!doc.revealSearchMatch(Self.match("quokka", run: "run-9")))
    }

    @Test @MainActor func aMatchDeepInALongPromptIsOnScreen() throws {
        let (scroll, doc) = Self.document()
        let long = String(repeating: "Pasted line of log output.\n", count: 80) + "the wombat failed"
        doc.setItems(Self.turn("3", prompt: long, note: "Checking.", answer: "Done."), pinToBottom: true)
        scroll.layoutSubtreeIfNeeded()
        let match = Self.match("wombat", run: "run-3", role: .user)
        #expect(doc.revealSearchMatch(match))
        let index = try #require(doc.indexOfItem(id: "p3"))
        let range = try #require(match.terms.ranges(in: doc.plainTextForCopy(at: index)).first)
        let word = try #require(doc.characterRects(forItemAt: index, localRange: range).first)
        #expect(scroll.contentView.bounds.intersects(word))
    }

    @Test @MainActor func aMatchWaitsForTheViewportToHaveASize() throws {
        let (scroll, doc) = Self.document(height: 0)
        #expect(doc.revealSearchMatch(Self.match("quokka", run: "run-1", role: .assistant)))
        scroll.setFrameSize(NSSize(width: 720, height: 320))
        scroll.layoutSubtreeIfNeeded()
        #expect(try Self.isVisible("1-note-b0", doc, scroll))
    }

    @Test @MainActor func anOpenPeekMovesBetweenMatchesInOneSession() {
        let controller = PCodePeekController()
        var target = PCodePeekTarget(
            sessionID: "a", title: "A", subtitle: nil, directory: "/tmp", turnsHint: nil, updatedDate: nil,
            isOpen: false, paneID: nil, info: nil)
        target.searchMatch = Self.match("quokka", run: "run-1")
        controller.peekFromMenu(target)
        target.searchMatch = Self.match("quokka", run: "run-2")
        controller.peekFromMenu(target)
        #expect(controller.target?.searchMatch?.turnID == "run-2")
        // Handing over to the pointer: rows it only crosses on its way to the card don't count.
        var clock: TimeInterval = 100
        var scheduled: [DispatchWorkItem] = []
        controller.now = { clock }
        controller.pointerLocation = { CGPoint(x: 10, y: 10) }
        controller.scheduleAfter = { delay, work in clock += delay; scheduled.append(work) }
        controller.releasePin()
        target.searchMatch = Self.match("quokka", run: "run-3")
        controller.rowHoverChanged(target, hovering: true)
        #expect(controller.target?.searchMatch?.turnID == "run-2")
        // Resting on one shows it.
        while !scheduled.isEmpty, controller.target?.searchMatch?.turnID == "run-2" {
            scheduled.removeFirst().perform()
        }
        #expect(controller.target?.searchMatch?.turnID == "run-3")
        controller.dismiss()
    }
}
