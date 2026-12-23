import CoreGraphics
import Testing
@testable import Pcode

/// The decisions behind applying a projection, over plain values: `PCodeTranscriptChange`,
/// `PCodeTranscriptAnchorSearch` and `PCodeTranscriptOpenRows`.
extension PCodeTranscriptTests {
    private static func row(_ id: String, revision: UInt64 = 0, spacing: CGFloat = 8) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id, payload: .prose(markdown: id, referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: spacing, revision: revision)
    }

    private static func rows(_ ids: String) -> [PCodeTranscriptItem] { ids.map { row(String($0)) } }

    private static func entry(_ id: String) -> PCodeToolGroupEntry {
        PCodeToolGroupEntry(
            id: id,
            content: .tool(PCodePeekToolCall(
                id: 1, name: "read_file", detail: id, failed: false, elapsedSeconds: 0.1, command: "")),
            depth: 0)
    }

    private static func group(
        _ id: String, _ entries: [String], expanded: Bool = false, revision: UInt64 = 0, depth: Int = 0,
        steps: [PCodeToolGroupPayload.WorkStep] = []
    ) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id,
            payload: .toolGroup(PCodeToolGroupPayload(
                entries: entries.map(entry), isExpanded: expanded,
                noteCount: steps.isEmpty ? 0 : 1, workSteps: steps)),
            revision: revision, depth: depth)
    }

    private static func note(_ id: String) -> PCodeToolGroupPayload.WorkStep { .note(id: id, excerpt: id) }

    /// Rows of `height`, stacked without gaps.
    private static func layout(_ items: [PCodeTranscriptItem], height: CGFloat = 100)
        -> [PCodeTranscriptLayoutEngine.Entry]
    {
        items.enumerated().map { index, item in
            .init(id: item.id, yOffset: CGFloat(index) * height, height: height, spacingAfter: 0,
                  isMeasured: true, minHeight: 0)
        }
    }

    // MARK: Changed range

    @Test(arguments: [
        ("abcd", "abcd", 4..<4, 4..<4), ("", "", 0..<0, 0..<0), ("", "ab", 0..<0, 0..<2), ("ab", "", 0..<2, 0..<0),
        ("ab", "abc", 2..<2, 2..<3), ("abc", "ab", 2..<3, 2..<2), ("abd", "abcd", 2..<2, 2..<3),
        ("abcd", "aXd", 1..<3, 1..<2), ("abc", "aXc", 1..<2, 1..<2),
        // A repeated row counts once, as part of the start, never at both ends.
        ("aa", "a", 1..<2, 1..<1), ("a", "aa", 1..<1, 1..<2),
    ])
    func changeCoversOnlyTheRowsThatDiffer(
        _ old: String, _ new: String, _ oldRows: Range<Int>, _ newRows: Range<Int>
    ) {
        let change = PCodeTranscriptChange(from: Self.rows(old), to: Self.rows(new))
        #expect(change.oldRows == oldRows)
        #expect(change.newRows == newRows)
        #expect(change.isEmpty == (old == new))
        #expect(change.isInPlace == (old.count == new.count))
    }

    @Test func changeTrustsTheKnownPrefix() {
        // The first row differs, but the caller says it has been compared already.
        let change = PCodeTranscriptChange(from: Self.rows("abc"), to: Self.rows("Xbd"), knownPrefix: 1)
        #expect(change.oldRows == 2..<3)
        #expect(change.newRows == 2..<3)
    }

    @Test func rowsMatchByWhatTheyShow() {
        let match = PCodeTranscriptChange.rowsMatch
        #expect(match(Self.row("a", revision: 1), Self.row("a", revision: 1)))
        #expect(!match(Self.row("a", revision: 1), Self.row("a", revision: 2)))
        #expect(!match(Self.row("a"), Self.row("a", spacing: 9)))
        #expect(!match(Self.row("a"), Self.row("a").withDepth(1)))
        // A group has no revision of its own to go by.
        #expect(match(Self.group("g", ["x"], revision: 1), Self.group("g", ["x"], revision: 5)))
        #expect(!match(Self.group("g", ["x"]), Self.group("g", ["x", "y"])))
        func heading(_ text: String, _ tone: PCodeNoteTone, revision: UInt64 = 0) -> PCodeTranscriptItem {
            PCodeTranscriptItem(id: "n", payload: .note(text: text, tone: tone), revision: revision)
        }
        #expect(match(heading("Commands", .commandHeading), heading("Commands", .commandHeading, revision: 3)))
        #expect(!match(heading("Commands", .commandHeading), heading("2 commands", .commandHeading)))
        #expect(!match(heading("Loaded", .info), heading("Loaded", .info, revision: 3)))
    }

    // MARK: Row updates and revisions

    @Test func rowUpdateDecidesTheRevisionToStore() {
        let update = PCodeTranscriptChange.rowUpdate
        #expect(update(Self.row("a", revision: 3), Self.row("a", revision: 3)) == .keep)
        // Backed by a message: its own revision, even a lower one.
        #expect(update(Self.row("a", revision: 3), Self.row("a", revision: 2)) == .update(Self.row("a", revision: 2)))
        // Made up by the projection: one past the row on display.
        #expect(update(Self.group("g", ["x"], revision: 3), Self.group("g", ["x", "y"]))
            == .update(Self.group("g", ["x", "y"], revision: 4)))
        #expect(update(Self.group("g", ["x"], revision: 3), Self.group("g", ["x", "y"], revision: 9))
            == .update(Self.group("g", ["x", "y"], revision: 9)))
        // Another row, or the same ID as another kind.
        #expect(update(Self.row("a"), Self.row("b")) == .replace(Self.row("b")))
        #expect(update(Self.row("a", revision: 3), Self.group("a", ["x"])) == .replace(Self.group("a", ["x"])))
    }

    @Test func revisingARowKeepsEverythingElse() {
        let prompt = PCodeTranscriptItem(
            id: "p", payload: .prompt(label: "", text: "Go", isSide: false), spacingAfter: 3, revision: 1,
            depth: 2, turnID: "turn", isMainTurnPrompt: true, promptSource: "job")
        let revised = prompt.revised(after: Self.row("p", revision: 6))
        #expect(revised.revision == 7)
        #expect(revised.payload == prompt.payload && revised.spacingAfter == 3 && revised.depth == 2)
        #expect(revised.turnID == "turn" && revised.isMainTurnPrompt && revised.promptSource == "job")
    }

    // MARK: Changes above a pinned view

    @Test func tailTopOnlyForAChangeWhollyAboveTheViewport() {
        let old = Self.rows("abcd")
        let entries = Self.layout(old)
        let replaced = PCodeTranscriptChange(from: old, to: Self.rows("aXYcd"))
        #expect(replaced.oldRows == 1..<2)
        #expect(replaced.tailTop(ifAbove: 200, in: entries) == 200)
        #expect(replaced.tailTop(ifAbove: 199.6, in: entries) == 200)
        #expect(replaced.tailTop(ifAbove: 199, in: entries) == nil)

        // Nothing removed: the insertion point counts.
        let inserted = PCodeTranscriptChange(from: old, to: Self.rows("aXbcd"))
        #expect(inserted.tailTop(ifAbove: 100, in: entries) == 100)
        #expect(inserted.tailTop(ifAbove: 99, in: entries) == nil)

        // Nothing follows the change.
        let appended = PCodeTranscriptChange(from: old, to: Self.rows("abcdX"))
        #expect(appended.tailTop(ifAbove: 1000, in: entries) == nil)
    }

    // MARK: Anchors

    private static func search(
        _ newIDs: Set<String>, groups: [String: String] = [:], notes: [String: String] = [:],
        oldNotes: [String: String] = [:], raw: [PCodeTranscriptItem] = []
    ) -> PCodeTranscriptAnchorSearch {
        PCodeTranscriptAnchorSearch(
            newIDs: newIDs, groupIDByRawItemID: groups, narrationIDByRawItemID: notes,
            oldNarrationIDByRawItemID: oldNotes, rawItems: raw)
    }

    @Test func anchorTakesTheTopmostSurvivorThenTheNearestRow() {
        let old = Self.rows("abcdef")
        func anchor(_ surviving: Set<String>) -> PCodeTranscriptAnchor? {
            var search = Self.search(surviving)
            return search.anchor(
                in: old, entries: Self.layout(old), visible: 2..<4, viewportTop: 250, answerTextFrom: nil)
        }
        #expect(anchor(["a", "c", "d"]) == .init(id: "c", offsetFromTop: 50, viewportTop: 250))
        #expect(anchor(["a", "d", "e"]) == .init(id: "d", offsetFromTop: -50, viewportTop: 250))
        // Nothing on screen survives: below wins over above, nearest first, at its top.
        #expect(anchor(["a", "b", "e", "f"]) == .init(id: "e", offsetFromTop: 0, viewportTop: 250))
        #expect(anchor(["a", "b"]) == .init(id: "b", offsetFromTop: 0, viewportTop: 250))
        #expect(anchor([]) == nil)
    }

    @Test func anchorPrefersVisibleAnswerTextBelowTheChange() {
        let old = [Self.group("g", ["x"]), Self.row("before"), Self.group("h", ["y"]), Self.row("answer")]
        func anchorID(visible: Range<Int>, answerTextFrom: Int?) -> String? {
            var search = Self.search(["g", "before", "h", "answer"])
            return search.anchor(
                in: old, entries: Self.layout(old), visible: visible, viewportTop: 0,
                answerTextFrom: answerTextFrom)?.id
        }
        #expect(anchorID(visible: 0..<4, answerTextFrom: nil) == "g")
        #expect(anchorID(visible: 0..<4, answerTextFrom: 2) == "answer")
        #expect(anchorID(visible: 0..<4, answerTextFrom: 0) == "before")
        // The answer is off screen, or nothing follows the change.
        #expect(anchorID(visible: 0..<3, answerTextFrom: 2) == "g")
        #expect(anchorID(visible: 0..<4, answerTextFrom: 4) == "g")
    }

    @Test func survivingRowIsTheOneThatTookItIn() {
        // Joined a group, or a note.
        var joined = Self.search(["g", "n"], groups: ["x": "g", "gone": "missing"], notes: ["m": "n"])
        #expect(joined.survivingID(for: Self.row("x")) == "g")
        #expect(joined.survivingID(for: Self.row("m")) == "n")
        #expect(joined.survivingID(for: Self.row("gone")) == nil)

        // A group that goes stands for its first listed row, else the group that has it now.
        var ungrouped = Self.search(["y", "merged"], groups: ["x": "merged"])
        #expect(ungrouped.survivingID(for: Self.group("old", ["x", "y"])) == "y")
        #expect(ungrouped.survivingID(for: Self.group("old", ["x"])) == "merged")

        // A work group goes by its steps, and a note step by its message's first row.
        let raw = Self.rows("jkl")
        let oldNotes = ["j": "note", "k": "note", "l": "note"]
        var split = Self.search(["k", "l", "x"], oldNotes: oldNotes, raw: raw)
        let work = Self.group("work", ["x"], steps: [Self.note("note"), .entry(Self.entry("x"))])
        #expect(split.survivingID(for: work) == "k")
        let narration = PCodeTranscriptItem(
            id: "note",
            payload: .narration(PCodeNarrationPayload(
                messageID: "note", markdown: "", excerpt: "", referenceDefinitions: "", hasMore: false,
                isExpanded: false)))
        #expect(split.survivingID(for: narration) == "k")
    }

    // MARK: Open groups that split

    @Test func openRowsFindTheGroupsThatTakeThemIn() throws {
        func payload(_ item: PCodeTranscriptItem) throws -> PCodeToolGroupPayload {
            guard case .toolGroup(let payload) = item.payload else { throw CancellationError() }
            return payload
        }
        let steps = [Self.note("n")]
        let open = PCodeTranscriptOpenRows(in: [
            Self.group("closed", ["hidden"]),
            Self.group("work", ["x", "y"], expanded: true, steps: steps),
            Self.row("n").withDepth(1),
            Self.group("inner", ["x", "y"], depth: 1),
            Self.row("answer"),
            Self.row("child").withDepth(1),
        ])
        #expect(!open.isEmpty)
        // A work group takes in listed rows and the calls inside listed groups.
        #expect(open.isAnyInside(try payload(Self.group("w2", [], steps: steps))))
        #expect(open.isAnyInside(try payload(Self.group("w2", ["y"], steps: [Self.note("other")]))))
        #expect(!open.isAnyInside(try payload(Self.group("w2", ["z"], steps: [.marker(Self.entry("n"))]))))
        // A plain group only takes in rows that were listed themselves.
        #expect(!open.isAnyInside(try payload(Self.group("t", ["x"]))))
        #expect(open.isAnyInside(try payload(Self.group("t", ["inner"]))))
        // Rows under anything but an expanded group do not count.
        #expect(!open.isAnyInside(try payload(Self.group("t", ["child", "answer", "hidden"]))))
        #expect(PCodeTranscriptOpenRows(in: [Self.group("closed", ["x"]), Self.row("a")]).isEmpty)
    }
}
