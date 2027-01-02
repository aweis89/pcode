import Foundation
import Testing
import UIKit

@testable import PcodeMobile

struct ModelsTests {
    private func decode(_ json: String) throws -> ServerMessage {
        try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    @Test func aMacSaysWhetherItAnswersPings() throws {
        #expect(try decode(#"{"type": "hello", "version": 2, "pings": true}"#) == .hello(version: 2, pings: true))
    }

    @Test func aMessageFromANewerServerIsIgnoredNotAnError() throws {
        #expect(try decode(#"{"type": "confetti", "amount": 3}"#) == .unknown)
        // Fields this app doesn't know are dropped too.
        #expect(try decode(#"{"type": "hello", "version": 2, "extra": []}"#) == .hello(version: 2))
    }

    @Test func rowsReplaceByIDAndOthersAppend() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode("""
            {"type": "transcript", "session": "s", "truncated": false,
             "rows": [{"id": "r0", "kind": "prompt", "text": "hi"},
                      {"id": "r1", "kind": "answer", "text": "Hel", "state": "running"}]}
            """))
        transcript.apply(try decode("""
            {"type": "rows", "session": "s",
             "rows": [{"id": "r1", "kind": "answer", "text": "Hello", "state": "done"},
                      {"id": "r2", "kind": "tool", "text": "ls", "title": "shell"}]}
            """))
        #expect(transcript.rows.map(\.text) == ["hi", "Hello", "ls"])
        #expect(transcript.isLoaded)
    }

    @Test func whatIsAddedToARowGoesOnItsText() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode("""
            {"type": "rows", "session": "s", "appended": {},
             "rows": [{"id": "r1", "kind": "answer", "text": "Caf", "state": "running"}]}
            """))
        // The accent is a character of its own, sent after its letter.
        for text in ["e", "\u{301} \u{1F468}", "\u{200D}\u{1F469}\r", "\n"] {
            transcript.apply(.rows(session: "s", rows: [], appended: ["r1": text, "gone": "x"]))
        }
        #expect(transcript.rows.map(\.text) == ["Cafe\u{301} \u{1F468}\u{200D}\u{1F469}\r\n"])
        transcript.apply(try decode("""
            {"type": "rows", "session": "s", "appended": {"r1": "end"},
             "rows": [{"id": "r2", "kind": "tool", "text": "ls"}]}
            """))
        #expect(transcript.rows.map(\.id) == ["r1", "r2"] && transcript.rows[0].text.hasSuffix("\r\nend"))
        #expect(transcript.rows[0].state == "running")
    }

    @Test func anotherSessionsRowsAreNotMixedIn() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(.rows(session: "other", rows: [Row(id: "r0", kind: "note", text: "x")]))
        transcript.apply(.ended(session: "other", message: "gone"))
        #expect(transcript == Transcript(session: "s"))
    }

    @Test func aSessionThatEndedIsNoLongerWorking() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode(
            #"{"type": "status", "session": "s", "working": true, "queued": ["next"]}"#))
        #expect(transcript.isWorking && transcript.queued == ["next"])
        transcript.apply(.ended(session: "s", message: "gone"))
        #expect(!transcript.isWorking && transcript.queued.isEmpty)
    }

    @Test func markdownSplitsIntoBlocks() {
        let markdown = "# Title\nOne\ntwo\n\n```swift\nlet a = 1\n\n# not a heading\n```\nAfter\n\n---\n> said\n> so"
        #expect(MarkdownBlock.parse(markdown) == [
            .heading(1, "Title"), .text("One\ntwo"),
            .code("swift", "let a = 1\n\n# not a heading"), .text("After"), .rule, .quote(nil, [.text("said\nso")]),
        ])
        #expect(MarkdownBlock.parse("```a``` is inline\r\n- x\r\n- y") == [
            .text("```a``` is inline"),
            .list([.init(depth: 0, marker: "•", text: "x"), .init(depth: 0, marker: "•", text: "y")]),
        ])
        #expect(MarkdownBlock.parse("```\nstill typing") == [.code("", "still typing", isOpen: true)])
    }

    @Test func listsKeepTheirLevelsAndWrappedLines() {
        let markdown = "Intro:\n- one\n  goes on\n- [x] two\n   1. inner\n   2. next\n\n- three\n\nAfter **it**"
        #expect(MarkdownBlock.parse(markdown) == [
            .text("Intro:"),
            .list([
                .init(depth: 0, marker: "•", text: "one goes on"),
                .init(depth: 0, marker: "☑", text: "two"),
                .init(depth: 1, marker: "1.", text: "inner"),
                .init(depth: 1, marker: "2.", text: "next"),
                .init(depth: 0, marker: "•", text: "three"),
            ]),
            .text("After **it**"),
        ])
        // Bold at the start of a line is not a list.
        #expect(MarkdownBlock.parse("**Bold** text") == [.text("**Bold** text")])
    }

    @Test func tablesAreReadWithPipesInCode() {
        let markdown = "| a | b |\n|---|:-:|\n| `x|y` | 1 \\| 2 |\n| only |\nEnd"
        #expect(MarkdownBlock.parse(markdown) == [
            .table(.init(
                headers: ["a", "b"], alignments: [.natural, .center], rows: [["`x|y`", "1 | 2"], ["only"]])),
            .text("End"),
        ])
        // Its second line has not come in yet.
        #expect(MarkdownBlock.parse("| a | b |") == [.text("| a | b |")])
    }

    @Test func blocksStillArrivingWaitForWhatTheyAre() {
        func streaming(_ text: String) -> [MarkdownBlock] { MarkdownBlock.parse(text, isStreaming: true) }
        // Neither a table's header nor a fence's language shows as text first.
        for start in ["| a | b |", "| a | b |\n", "| a | b |\n|", "```cha"] {
            #expect(streaming("So:\n" + start) == [.text("So:")])
        }
        // Rows come whole.
        let table = MarkdownBlock.Table(headers: ["a", "b"], alignments: [.left, .right], rows: [["1", "2"]])
        #expect(streaming("| a | b |\n|:--|--:|\n| 1 | 2 |\n| 3 |") == [.table(table)])
        #expect(streaming("a | b\n:--|--:\n1 | 2\nchec") == [.table(table)])
        #expect(streaming("a | b\n:--|--:\n1 | 2\nAfter it\n") == [.table(table), .text("After it")])
        #expect(streaming("So:\n``") == [.text("So:")])
        #expect(streaming("a|b, not a table\nmore") == [.text("a|b, not a table\nmore")])
        #expect(streaming("```chart\nbar") == [.code("chart", "bar", isOpen: true)])
        #expect(streaming("```chart\nbar\n```") == [.code("chart", "bar")])
    }

    @Test func quotesHoldBlocksAndMayBeCallouts() {
        let markdown = "> [!WARNING]\n> Rewrites it:\n>\n> - Back up\n>\n> ```sh\n>   make\n> ```\n>\n> > inner\n\n> two"
        #expect(MarkdownBlock.parse(markdown) == [
            .quote(.warning, [
                .text("Rewrites it:"), .list([.init(depth: 0, marker: "•", text: "Back up")]), .code("sh", "  make"),
                .quote(nil, [.text("inner")]),
            ]),
            .quote(nil, [.text("two")]),
        ])
        for text in ["[!NOTE]", "[!NOTE] inline", "[!DANGER]"] {
            #expect(MarkdownBlock.parse("> " + text) == [.quote(nil, [.text(text)])])
        }
        // Its marker never shows on the way in.
        for start in [">", "> [", "> [!warn", "> [!WARNING]", "> [!WARNING]\n", "> [!WARNING]\n>", ">\n", "> | a | b |\n"] {
            #expect(MarkdownBlock.parse("So:\n" + start, isStreaming: true) == [.text("So:")])
        }
        #expect(MarkdownBlock.parse("> [!TIP]\n> Try", isStreaming: true) == [.quote(.tip, [.text("Try")])])
        let table = MarkdownBlock.Table(headers: ["a", "b"], alignments: [.natural, .natural], rows: [["1", "2"]])
        #expect(MarkdownBlock.parse("> | a | b |\n> |---|---|\n> | 1 | 2 |\n", isStreaming: true) == [.quote(nil, [.table(table)])])
        // Only the outermost quote can be one.
        #expect(MarkdownBlock.parse("> [!NOTE]\n> x\n>\n> > [!TIP]\n> > inner") == [
            .quote(.note, [.text("x"), .quote(nil, [.text("[!TIP]\ninner")])]),
        ])
        #expect(MarkdownBlock.parse("> [a", isStreaming: true) == [.quote(nil, [.text("[a")])])
    }

    @Test func aTablePicksTheLayoutItsCellsNeed() {
        func layout(_ rows: [[String]]) -> TableLayout {
            TableLayout(.init(headers: ["Name"] + rows[0].dropFirst().map { _ in "x" }, alignments: [], rows: rows))
        }
        let long = "What it does, in enough words to need two lines"
        #expect(layout([["a", long], ["b", "short"]]).wrapping == 1)
        #expect(layout([["a", String(repeating: long, count: 4)]]).wrapping == nil)
        #expect(layout([["a", long, long]]).wrapping == nil)
        let numbers = layout([["a", "1", "2 ms", "—"], ["b", "3", "4 ms", "5"]])
        #expect(numbers.isForComparing && numbers.alignments == [.left, .right, .right, .right])
        #expect(!layout([["a", "web", "api"]]).isForComparing)
        let named = layout([["app/ios/Sources/TableBlock.swift", "1", "2"]])
        #expect(named.isForComparing && named.hasLongNames && !numbers.hasLongNames)
        #expect(!layout([[long + long, "1", "2"]]).isForComparing)
        // Units the rule for figures doesn't know, in columns said to be figures.
        let declared = MarkdownBlock.Table(
            headers: ["a", "b", "c"], alignments: [.left, .right, .right], rows: [["x", "2 users", "3 users"]])
        #expect(TableLayout(declared).isForComparing)
        #expect(TableLayout(.init(headers: ["a", "b"], alignments: [], rows: [])).isForComparing)
    }

    private func row(_ id: String, _ kind: String, state: String? = nil, final: Bool? = nil) -> Row {
        Row(id: id, kind: kind, text: id, state: state, label: kind == "tool" ? id : nil, final: final)
    }

    @Test func titledThoughtsKeepOneIdentityAcrossToolsAndDeltas() {
        let first = Row(id: "a", kind: "thinking", text: "**Checking screenshot**")
        var work = Work(id: "w", steps: [first, row("build", "tool")], thinking: .shown)
        #expect(work.inlineThoughts.map(\.id) == ["a"])
        work.steps.append(Row(id: "b", kind: "thinking", text: "**", state: "running"))
        #expect(work.inlineThoughts.map(\.captions) == [["Checking screenshot"]])
        work.steps[2].text += "Verifying menu*"
        #expect(work.inlineThoughts.map(\.id) == ["a"])
        #expect(work.inlineThoughts.map(\.captions) == [["Checking screenshot", "Verifying menu"]])
        #expect(work.visible(in: .autoCollapsed).inlineThoughts.map(\.id) == ["b"])
        #expect(work.visible(in: .hidden).inlineThoughts.isEmpty)
        work.steps[2].text += "*\n\nIt fits."
        #expect(work.inlineThoughts.map(\.id) == ["a", "b"])
        #expect(work.inlineThoughts.last?.captions.isEmpty == true)
        #expect(work.listed.map(\.id) == ["a", "build", "b"])
    }

    @Test func onlyPlainTitlesJoinAndMessagesEndTheRun() {
        func thought(_ text: String) -> Row { row(text, "thinking") }
        let work = Work(id: "w", steps: [
            thought("## One"), thought("__Two__"), row("update", "answer"),
            thought("**Three**"), row("note", "note"), thought("**Four**"),
        ], thinking: .shown)
        #expect(work.inlineThoughts.map(\.captions) == [["One", "Two"], ["Three"], ["Four"]])
        #expect(thought("**Checking file_names**").thoughtCaption == "Checking file_names")
        for text in ["Short sentence.", "**Title** and text", "**Checking `file`**", "# [link](url)",
                     "**Checking _important_ files**", "# Checking _important_ files",
                     "**\(String(repeating: "a", count: 97))**"] {
            #expect(thought(text).thoughtCaption == nil)
        }
    }

    @Test func thinkingStreamsThenFoldsWithoutCountingAsAnAction() {
        var transcript = Transcript(session: "s")
        transcript.apply(.rows(session: "s", rows: [row("ask", "prompt"), row("t", "thinking", state: "running")]))
        transcript.apply(.rows(session: "s", rows: [], appended: ["t": "hought"]))
        let live = TranscriptItem.items(transcript.rows, isWorking: true)
        guard case .work(let work) = live.last else { Issue.record("Missing live work"); return }
        #expect(work.inlineThoughts.map(\.first.text) == ["thought"])
        #expect(work.summary.isEmpty)

        transcript.apply(.rows(session: "s", rows: [row("t", "thinking", state: "done"), row("reply", "answer")]))
        let folded = TranscriptItem.items(transcript.rows, isWorking: false)
        guard case .work(let settled) = folded[1] else { Issue.record("Missing settled work"); return }
        #expect(settled.inlineThoughts.isEmpty && settled.listed.map(\.id) == ["t"])
        let shown = TranscriptItem.items(transcript.rows, isWorking: false, thinking: .shown)
        guard case .work(let expanded) = shown[1] else { Issue.record("Missing expanded work"); return }
        #expect(expanded.inlineThoughts.map(\.id) == ["t"])
        #expect(TranscriptItem.reading(of: shown)?.start == "reply")
        let hidden = TranscriptItem.items(transcript.rows, isWorking: false, thinking: .hidden)
        #expect(hidden.map(\.id) == ["ask", "reply"])
    }

    @Test func aWarningDoesNotCollapseAThoughtStillStreamingAboveIt() {
        var transcript = Transcript(session: "s")
        transcript.apply(.rows(session: "s", rows: [row("t", "thinking", state: "running")]))
        transcript.apply(.rows(session: "s", rows: [row("retry", "note", state: "warning")]))
        transcript.apply(.rows(session: "s", rows: [], appended: ["t": "hought"]))
        func inline() -> [String] {
            let items = TranscriptItem.items(transcript.rows, isWorking: true)
            guard case .work(let work) = items.first else { return [] }
            return work.inlineThoughts.map(\.first.text)
        }
        #expect(inline() == ["thought"])
        transcript.apply(.rows(session: "s", rows: [row("t", "thinking", state: "done")]))
        #expect(inline() == ["t"])
        transcript.apply(.rows(session: "s", rows: [row("next", "thinking", state: "running")]))
        #expect(inline().isEmpty)
    }

    @Test func aThoughtStaysOpenOverItsCallsUntilTheModelMovesOn() {
        func open(_ rows: [Row], isWorking: Bool = true) -> [String] {
            TranscriptItem.items(rows, isWorking: isWorking).flatMap { item -> [String] in
                guard case .work(let work) = item else { return [] }
                return work.inlineThoughts.map(\.id)
            }
        }
        var rows = [row("ask", "prompt"), row("old", "thinking", state: "done"), row("a", "tool", state: "done"),
                    row("t", "thinking", state: "done")]
        #expect(open(rows) == ["t"])
        rows += [row("b", "tool", state: "done"), row("c", "tool", state: "running")]
        #expect(open(rows) == ["t"])
        #expect(open(rows, isWorking: false).isEmpty)
        for next in [row("so far", "answer", state: "running"), row("more", "prompt"),
                     row("halt", "note", state: "stopped")] {
            #expect(open(rows + [next]).isEmpty)
        }
        #expect(open(rows + [row("so far", "answer", final: false), row("d", "tool", state: "running")]).isEmpty)
        // A title without words yet keeps the last thought; its first word takes over.
        #expect(open(rows + [Row(id: "u", kind: "thinking", text: "**", state: "running")]) == ["t"])
        #expect(open(rows + [Row(id: "u", kind: "thinking", text: "**Ch", state: "running")]) == ["u"])
        // Blocks of thinking in a row are read as one thought.
        #expect(open(rows + [row("u", "thinking", state: "done"), row("v", "thinking", state: "running")]) == ["u", "v"])
        // One that opens with a title starts anew, and so does prose after a title.
        func thought(_ id: String, _ text: String) -> Row { Row(id: id, kind: "thinking", text: text, state: "done") }
        #expect(open(rows + [thought("u", "**Plan**\n\nBody"), thought("v", "**Next**\n\nBody")]) == ["v"])
        #expect(open(rows + [thought("u", "**Plan**"), thought("v", "Prose")]) == ["v"])
        // Blank text says nothing.
        #expect(open(rows + [thought("u", "\n"), Row(id: "v", kind: "answer", text: "\n\n", final: false)]) == ["t"])
    }

    @Test func aWarningDoesNotMoveAnOpenThoughtAboveAnEarlierAnswer() {
        let rows = [row("ask", "prompt"), row("a", "tool", state: "done"), row("m", "answer", final: true),
                    row("t", "thinking", state: "done"), row("b", "tool", state: "running"),
                    row("retry", "note", state: "warning")]
        let live = TranscriptItem.items(rows, isWorking: true).map(\.id)
        #expect(live.prefix(5) == ["ask", "work after ask", "m", "work after m", "retry"])
        #expect(TranscriptItem.items(rows, isWorking: false).map(\.id) == ["ask", "work after ask", "m", "retry"])
    }

    @Test func aLongConversationIsLaidOutFromItsLatestTurns() {
        func turn(_ id: String, _ size: Int) -> [TranscriptItem] {
            [.prompt(Row(id: "ask \(id)", kind: "prompt", text: "?")),
             .answer(Row(id: id, kind: "answer", text: String(repeating: "x", count: size)))]
        }
        let items = turn("a", 9000) + turn("b", 100) + turn("c", 3000) + turn("d", 2000)
        let latest = TranscriptItem.turns(before: items.count, of: items)
        #expect(items[latest].id == "ask c")
        // Whole turns only, and all of it in the end.
        let older = TranscriptItem.turns(before: latest, of: items)
        #expect(older == 0)
        #expect(TranscriptItem.turns(before: 0, of: items) == 0 && TranscriptItem.turns(before: 0, of: []) == 0)
        #expect(TranscriptItem.turns(before: 2, of: turn("a", 10)) == 0)
    }

    @Test func aFinishedTurnWithOneStretchOfWorkIsItsPromptOneLineAndItsAnswer() throws {
        var answer = row("done", "answer", final: true)
        answer.seconds = 65
        let items = TranscriptItem.items([
            row("ask", "prompt"), row("a", "tool", state: "done"), row("t", "thinking"),
            row("b", "tool", state: "failed"), answer, row("late", "tool", state: "done"), row("next", "prompt"),
        ], isWorking: false)
        #expect(items.map(\.id) == ["ask", "work after ask", "done", "next"])
        guard case .work(let work) = items[1] else { throw CancellationError() }
        #expect(work.steps.map(\.id) == ["a", "t", "b", "late"])
        #expect(work.title == "Worked 1m 5s" && work.summary == "3 actions, 1 failed")
    }

    @Test func aRunningTurnSaysWhatItDoesAndThenShowsTheAnswerComingIn() throws {
        func work(_ rows: [Row]) -> Work? {
            TranscriptItem.items(rows, isWorking: true).lazy.compactMap {
                if case .work(let work) = $0 { work } else { nil }
            }.first
        }
        var rows = [row("ask", "prompt")]
        #expect(work(rows)?.title == "Thinking")
        #expect(TranscriptItem.items(rows, isWorking: true, isWaiting: true).map(\.id) == ["ask"])
        // Thinking alone stays on Thinking; once any action runs, it stays on Working without
        // flashing command names or jumping back to Thinking between calls.
        #expect(work(rows + [row("t", "thinking", state: "running")])?.title == "Thinking")
        #expect(work(rows + [row("a", "tool", state: "running")])?.title == "Working")
        #expect(work(rows + [row("a", "tool", state: "done")])?.title == "Working")
        #expect(work(rows + [row("a", "tool", state: "done"), row("t", "thinking", state: "running")])?.title == "Working")
        var trimmedPrompt = row("ask", "prompt")
        trimmedPrompt.omitted = 2
        #expect(work([trimmedPrompt])?.title == "Working")
        #expect(work([trimmedPrompt, row("reply", "answer", state: "running", final: false)])?.title == "Answering")
        rows += [row("a", "tool", state: "done"), row("so far", "answer", final: false)]
        // Until a step follows it, it may be the answer.
        #expect(TranscriptItem.items(rows, isWorking: true).map(\.id) == ["ask", "work after ask", "so far"])
        #expect(work(rows)?.title == "Answering")
        // Answering wins even if an earlier background tool is still marked running.
        #expect(work([row("ask", "prompt"), row("bg", "tool", state: "running"),
                      row("reply", "answer", state: "running", final: false)])?.title == "Answering")
        rows.append(row("b", "tool", state: "running"))
        // It stays where it was said, and the work goes on below it.
        let items = TranscriptItem.items(rows, isWorking: true)
        #expect(items.map(\.id) == ["ask", "work after ask", "so far", "work after so far"])
        guard case .work(let before) = items[1], case .work(let after) = items[3] else { return #expect(Bool(false)) }
        #expect(!before.isRunning && after.title == "Working")
        #expect(TranscriptItem.reading(of: items) == nil)
    }

    @Test func onlyWorkMakesTheViewGoOnFromWhatWasSaid() {
        func goesOn(_ rows: [Row]) -> Bool {
            TranscriptItem.goesOn(after: "said", in: TranscriptItem.items(rows, isWorking: true))
        }
        let said = [row("ask", "prompt"), row("said", "answer", final: false)]
        #expect(!goesOn(said))
        #expect(!goesOn(said + [row("t", "thinking")]))
        #expect(!goesOn(said + [row("more", "answer", final: false)]))
        #expect(goesOn(said + [row("t", "thinking"), row("a", "tool")]))
        // One given on purpose is where the reader is.
        #expect(!goesOn([row("ask", "prompt"), row("said", "answer", final: true), row("a", "tool")]))
    }

    @Test func aTurnKeepsItsMessagesAndSaysItsTimeOnce() {
        var done = row("done", "answer", final: true)
        done.seconds = 192
        let turn = [row("ask", "prompt"), row("note", "answer", final: false), row("a", "tool"), row("b", "tool"),
                    row("full", "answer", final: false), row("c", "tool"), done]
        let items = TranscriptItem.items(turn, isWorking: false)
        #expect(items.map(\.id) == ["ask", "note", "work after note", "full", "work after full", "done"])
        let lines = items.compactMap { if case .work(let work) = $0 { "\(work.title) · \(work.summary)" } else { nil } }
        #expect(lines == ["2 actions · ", "1 action · 3m 12s in total"])
        // One a job started has no prompt, and doesn't change the line of the one before it.
        var woken = row("woken", "answer", final: true)
        woken.seconds = 5
        let next = TranscriptItem.items(
            [row("ask", "prompt"), row("a", "tool"), done, row("b", "tool"), woken], isWorking: false)
        #expect(next.compactMap { if case .work(let work) = $0 { work.title } else { nil } }
            == ["Worked 3m 12s", "Worked 5s"])
        // What the user said meanwhile doesn't start the count again.
        let steered = TranscriptItem.items(
            [row("ask", "prompt"), row("a", "tool"), row("also", "prompt"), row("b", "tool"), done], isWorking: false)
        #expect(steered.compactMap { if case .work(let work) = $0 { "\(work.title) · \(work.summary)" } else { nil } }
            == ["1 action · ", "1 action · 3m 12s in total"])
        // The time is not lost when the last message follows another one.
        let signedOff = TranscriptItem.items(
            [row("ask", "prompt"), row("a", "tool"), row("full", "answer", final: false), done], isWorking: false)
        #expect(signedOff.map(\.id) == ["ask", "work after ask", "full", "done"])
        guard case .work(let work) = signedOff[1] else { return #expect(Bool(false)) }
        #expect(work.title == "Worked 3m 12s")
    }

    @Test func aReplyDuringATurnAndALaterTurnKeepTheirPlaces() {
        let items = TranscriptItem.items([
            row("ask", "prompt"), row("a", "tool"), row("what?", "prompt"), row("reply", "answer", final: true),
            row("b", "tool"), row("done", "answer", final: true), row("c", "tool"), row("woke", "answer", final: true),
        ], isWorking: false)
        #expect(items.map(\.id) == [
            "ask", "work after ask", "what?", "reply", "work after reply", "done", "work after done", "woke",
        ])
        // A passing note doesn't fold the answer that is coming in.
        let live = TranscriptItem.items([
            row("ask", "prompt"), row("text", "answer", final: false), row("note", "note", state: "done"),
        ], isWorking: true)
        #expect(live.map(\.id) == ["ask", "text", "note"])
    }

    @Test func anAnswerIsReadFromTheLineOfWorkAboveIt() {
        func reading(_ rows: [Row], isWorking: Bool = false) -> TranscriptItem.Reading? {
            TranscriptItem.reading(of: TranscriptItem.items(rows, isWorking: isWorking))
        }
        let worked = [row("ask", "prompt"), row("a", "tool", state: "done")]
        let done = row("done", "answer", final: true)
        #expect(reading(worked + [done]) == .init(answer: "done", start: "work after ask"))
        // The same place while it is still coming in.
        let coming = row("done", "answer", state: "running", final: false)
        #expect(reading(worked + [coming], isWorking: true) == .init(answer: "done", start: "work after ask"))
        #expect(reading([row("ask", "prompt"), done]) == .init(answer: "done", start: "done"))
        #expect(reading(worked, isWorking: true) == nil)
        // A passing note is not news; a failure is.
        let passing = [row("ask", "prompt"), coming, row("note", "note", state: "done")]
        #expect(reading(passing, isWorking: true) == .init(answer: "done", start: "done"))
        #expect(reading(worked + [done, row("broke", "note", state: "failed")]) == nil)
    }

    @Test func failuresAndLoneNotesAreNotFoldedAway() {
        let items = TranscriptItem.items([
            row("ask", "prompt"), row("note", "note", state: "done"), row("ask 2", "prompt"),
            row("a", "tool", state: "stopped"), row("broke", "note", state: "failed"),
        ], isWorking: false)
        #expect(items.map(\.id) == ["ask", "note", "ask 2", "work after ask 2", "broke"])
        // An older pcode doesn't say which answer is final, so all are shown.
        let old = TranscriptItem.items([row("x", "answer"), row("y", "answer")], isWorking: false)
        #expect(old.map(\.id) == ["x", "y"])
    }

    @Test func computerMonograms() {
        func mark(_ name: String) -> String? {
            Server(name: name, address: "ws://localhost", access: Access(computer: "t"))?.monogram
        }
        #expect(mark("Studio MacBook Pro") == "SP")
        #expect(mark("desk-2") == "D2")
        #expect(mark("studio") == "SO")
        #expect(mark("x") == "X")
    }

    @Test func aServerNeedsAWebSocketAddress() {
        #expect(Server(address: " ws://127.0.0.1:8790 ", access: Access(computer: "t"))?.url.port == 8790)
        #expect(Server(address: "http://127.0.0.1", access: Access(computer: "t")) == nil)
        #expect(Server(address: "ws://:8790", access: Access(computer: "t")) == nil)
        #expect(Server(name: " ", address: "ws://a.example.ts.net:8790", access: Access(computer: "t"))?.name
            == "a.example.ts.net")
    }

    @Test func aSessionSaysWhatItRunsOn() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode("""
            {"type": "model", "session": "s", "model": "claude:claude-opus-5-6",
             "choice": "team:pair", "effort": "high"}
            """))
        #expect(transcript.choice == ModelChoice(model: "team:pair", effort: "high"))
        #expect(try decode("""
            {"type": "models", "efforts": ["low", "default"],
             "models": [{"id": "auto", "detail": "Now x", "effort": true}]}
            """) == .models([Model(id: "auto", detail: "Now x", effort: true)],
                            efforts: ["low", "default"]))
        #expect(try decode("""
            {"type": "models", "efforts": [], "frequent": ["auto"],
             "models": [{"id": "auto", "detail": "Now x", "effort": true}]}
            """) == .models([Model(id: "auto", detail: "Now x", effort: true)],
                            efforts: [], frequent: ["auto"]))
    }

    @Test func aSessionIsKnownByItsIDAndItsHosts() throws {
        guard case .sessions(let sessions, _) = try decode("""
            {"type": "sessions", "sessions": [
             {"id": "s1", "host": "aaaa1111", "title": "t", "project": "p", "model": "m",
              "state": "idle", "group": "read", "mark": "2:complete", "unseen": false, "updated": 1},
             {"id": "s2", "title": "t", "project": "p", "model": "m",
              "state": "idle", "unseen": true, "updated": 1}]}
            """) else { throw CancellationError() }
        #expect(sessions[0].isNamed("s1") && sessions[0].isNamed("aaaa1111"))
        #expect(!sessions[0].isNamed("s2"))
        // An older pcode says neither.
        #expect(sessions[1].group == nil && sessions[1].mark == nil)
    }

    @Test func searchingKeepsFrequentModelsFirstWithoutDuplicates() {
        let models = ["a:small", "b:small", "b:large", "c:small"].map { Model(id: $0, detail: "", effort: false) }
        let results = ModelResults(models: models, frequent: ["b:large", "c:small", "b:small"], search: "small")
        #expect(results.frequent.map(\.id) == ["c:small", "b:small"])
        #expect(results.sections.flatMap { $0.models.map(\.id) } == ["a:small"])
    }

    @Test func modelNamesAreShortened() {
        #expect(ModelName.short("claude:claude-opus-5-6") == "Opus 5.6")
        #expect(ModelName.short("grok:claude-haiku-5-5") == "Haiku 5.5")
        #expect(ModelName.short("team:pair") == "pair")
        #expect(ModelName.provider("openai-codex:gpt-6-luna") == "openai-codex")
        #expect(ModelName.provider("auto") == "")
    }

    @MainActor @Test func whenAComputerWasSeenIsRemembered() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID(), then = Date(timeIntervalSince1970: 1000)
        let machines = Machines(defaults: defaults)
        #expect(machines.state(of: id) == .unknown)
        machines.heard(from: id, after: 12, at: then)
        let next = Machines(defaults: defaults)
        #expect(next.lastSeen[id] == then && next.latency[id] == nil)
        next.forget(id)
        #expect(Machines(defaults: defaults).lastSeen.isEmpty)
        #expect(LastSeen.text(nil, now: then) == "Not seen yet")
        #expect(LastSeen.text(then, now: then + 59) == "Last seen just now")
        #expect(LastSeen.text(then, now: then + 300).contains("5 min"))
    }

    @Test func whyThereIsNoAnswerIsSaidInWords() {
        #expect(NoAnswer.reason(for: URLError(.cannotConnectToHost)) == NoAnswer.notPcode)
        #expect(NoAnswer.reason(for: URLError(.timedOut)) == NoAnswer.silent)
        #expect(NoAnswer.reason(for: URLError(.dnsLookupFailed)).contains("Turn on Tailscale"))
        #expect(NoAnswer.reason(for: URLError(.notConnectedToInternet)).contains("offline"))
        #expect(NoAnswer.reason(for: URLError(.unknown)) == NoAnswer.other)
    }

    @MainActor @Test func nothingIsGreenBeforeItAnswers() async throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // For whichever reason: on a busy machine the refusal can come after the time limit.
        func isUnreachable(_ state: MachineState) -> Bool {
            state == .unreachable(NoAnswer.notPcode) || state == .unreachable(NoAnswer.silent)
        }
        let gateway = Gateway(machines: Machines(defaults: defaults))
        let gone = try #require(Server(address: "ws://127.0.0.1:9", access: Access(computer: "t")))
        gateway.connect(to: gone)
        #expect(gateway.state(of: gone) == .connecting)
        while gateway.status == .connecting || gateway.status == .disconnected {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(isUnreachable(gateway.state(of: gone)))
        gateway.retry()
        #expect(isUnreachable(gateway.state(of: gone)))
        gateway.disconnect()
        // One it is not connected to is only ever checked.
        let other = try #require(Server(address: "ws://127.0.0.1:9", access: Access(computer: "t")))
        await gateway.ping(other)
        #expect(isUnreachable(gateway.state(of: other)))
        #expect(gateway.machines.lastSeen.isEmpty)
    }

    @Test func aStartedSessionsAnswerHasItsID() throws {
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "", "session": "s"}"#)
            == .done(tag: "t", error: "", session: "s"))
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "no"}"#)
            == .done(tag: "t", error: "no", session: nil))
        #expect(try decode(#"{"type": "projects", "projects": [{"path": "/a/b", "name": "b"}]}"#)
            == .projects([Project(path: "/a/b", name: "b")]))
    }

    @MainActor @Test func computersAreRememberedAndSwitchedBetween() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func open() -> ServerStore { ServerStore(defaults: defaults, keychain: Keychain(service: suite)) }

        let store = open()
        let home = try #require(Server(name: "Home", address: "ws://home", access: Access(computer: "h")))
        let work = try #require(Server(name: "Work", address: "ws://work", access: Access(computer: "w")))
        #expect(store.selected == nil)
        #expect(store.add(home) && store.add(work))
        #expect(store.selected == work)
        store.select(home.id)
        #expect(open().servers == [home, work] && open().selected == home)

        // The same address again is the same computer, with a new key.
        let renewed = try #require(Server(name: "Home", address: "ws://home", access: Access(computer: "new")))
        #expect(store.add(renewed))
        #expect(open().servers == [renewed, work] && open().selected == renewed)
        // A new code for the same computer keeps its place, with the messages that wait for it.
        let before = store.selection
        let moved = try #require(Server(name: "Home", address: "ws://moved", access: Access(computer: "new", code: "c")))
        #expect(store.add(moved) && store.selected == moved.replacing(renewed))
        #expect(store.selection.id == before.id && store.selection != before)
        #expect(open().servers == [moved.replacing(renewed), work])

        store.remove(moved.replacing(renewed))
        #expect(open().servers == [work] && open().selected == work)
        store.remove(work)
        #expect(open().selected == nil)
    }

    @MainActor @Test func aComputerThatWasListedTwiceIsListedOnce() throws {
        let suite = "test-\(UUID().uuidString)", keychain = Keychain(service: suite)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // As the app from before kept them: the Mac directly, another one, and it again through a relay.
        let ids = [UUID(), UUID(), UUID()]
        let saved = [
            ("Mac", "ws://mac.example.ts.net:8790"), ("Work", "ws://work.example.ts.net:8790"),
            ("Mac (relay)", "wss://relay.example.com/phone/key"),
        ]
        for order in [[0, 1, 2], [2, 1, 0]] {
            let list = order.map { ["id": ids[$0].uuidString, "name": saved[$0].0, "address": saved[$0].1] }
            defaults.set(try JSONSerialization.data(withJSONObject: list), forKey: "servers")
            defaults.set(ids[2].uuidString, forKey: "selectedServer")
            for (id, key) in zip(ids, ["k", "w", "k"]) {
                #expect(keychain.write(Access(computer: key).saved, for: id.uuidString))
            }
            for _ in 0..<2 {  // The second time as it is kept now.
                let store = ServerStore(defaults: defaults, keychain: keychain)
                #expect(Set(store.servers.map(\.name)) == ["Mac", "Work"] && store.servers.count == 2)
                #expect(store.selected?.id == ids[0])
                #expect(store.selected?.addresses.map(\.absoluteString) == [saved[0].1, saved[2].1])
            }
            guard case .missing = keychain.read(ids[2].uuidString) else { return #expect(Bool(false), "still there") }
        }
        // Scanned again, it is the same one, at what the new code says.
        let again = try #require(Server(name: "Mac", address: "ws://new.example.ts.net:8790", access: Access(computer: "k", code: "c")))
        let store = ServerStore(defaults: defaults, keychain: keychain)
        let kept = try #require(store.servers.first { $0.id == ids[0] })
        #expect(store.add(again) && store.servers.count == 2 && store.selected == again.replacing(kept))
        for id in [ids[0], ids[1]] { keychain.delete(id.uuidString) }
    }

    @MainActor @Test func twoComputersThatShareAnAddressAreBothKept() throws {
        let suite = "test-\(UUID().uuidString)", keychain = Keychain(service: suite)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerStore(defaults: defaults, keychain: keychain)
        let one = try #require(Server(address: "wss://r/phone/a", others: ["ws://name"], access: Access(computer: "a")))
        let two = try #require(Server(address: "ws://two", access: Access(computer: "b")))
        #expect(store.add(one) && store.add(two))
        var learned = two
        learned.learn(["ws://name"], over: nil)
        #expect(store.update(learned))
        #expect(ServerStore(defaults: defaults, keychain: keychain).servers == [one, learned])
        for id in [one.id, two.id] { keychain.delete(id.uuidString) }
    }

    @Test func whatAComputerSaysOfItsAddressesTakesNoneThatWorkedAway() throws {
        let start = try #require(Server(address: "ws://10.0.0.5:8790", others: ["wss://old/phone/k"], access: Access(computer: "k")))
        func learning(_ texts: [String], over current: String?) -> [String] {
            var server = start
            server.learn(texts, over: current.flatMap(URL.init(string:)))
            return server.addresses.map(\.absoluteString)
        }
        let given = ["ws://stale", "wss://new/phone/k"]
        #expect(learning(given, over: "ws://10.0.0.5:8790") == ["ws://10.0.0.5:8790"] + given)
        #expect(learning(given, over: "wss://old/phone/k") == ["ws://stale", "ws://10.0.0.5:8790", "wss://new/phone/k"])
        #expect(learning(["ws://a"], over: nil) == ["ws://a", "ws://10.0.0.5:8790"])  // The relay was turned off.
        #expect(learning([], over: nil) == start.addresses.map(\.absoluteString))
        #expect(learning(["ws://a", "ws://b", "ws://c", "ws://d"], over: nil) == ["ws://a", "ws://b", "ws://c"])
    }

    @Test func theSameStepSeveralTimesInARowIsListedOnce() {
        let work = Work(id: "w", steps: [
            row("a", "tool"), row("a2", "tool"), row("said", "answer"), row("a3", "tool"), row("a4", "tool", state: "failed"),
        ].map { step in
            var step = step
            if step.kind == "tool" { step.label = "Waited for CI" }
            return step
        })
        #expect(work.listed.map(\.times) == [2, 1, 1, 1])
        #expect(work.listed.map(\.id) == ["a", "said", "a3", "a4"])
        #expect(work.title == "4 actions, 1 failed")
    }

    @Test func promptThumbnailsMatchByPathAndKeepTheOrderOfThePrompt() {
        let first = MediaFile(path: "~/state dir/pcode/pastes/paste-0123456789ab.png", stamp: "1")
        let next = MediaFile(path: "~/state/pcode/pastes/paste-0123456789ac.png", pending: true)
        let text = "Compare\n\"\(first.path)\"\n\(next.path)\n\(next.path)"
        let sent = SentMessage(text, media: [next, first])
        #expect(sent.text == "Compare")
        #expect(sent.files.compactMap(\.media) == [first, next])
        #expect(SentMessage(text).files.allSatisfy { $0.isImage && $0.media == nil })
    }

    @Test func aSentMessageShowsItsFilesByNameAndNotByPath() {
        let image = "~/.local/state/pcode/pastes/paste-0123456789ab.png"
        let file = "/Users/me/.local/state/pcode/pastes/file-0123456789ab-My-notes.txt"
        let sent = SentMessage(SentMessage.compose("What is this?", files: [image, file]))
        #expect(sent.text == "What is this?")
        #expect(sent.files.map(\.name) == ["Image", "My-notes.txt"])
        #expect(sent.files.map(\.isImage) == [true, false])
        #expect(SentMessage(SentMessage.compose(" ", files: [image])).text.isEmpty)
        #expect(SentMessage("Describe this \(image)").text == "Describe this")
        #expect(SentMessage("\(image) What is this?").text == "What is this?")
        let other = "~/.local/state/pcode/pastes/paste-0123456789ac.png"
        #expect(SentMessage("Compare \(image) \(other)").text == "Compare")
        #expect(SentMessage("\(image) should look like \(other)").text == "Image 1 should look like Image 2")
        // Pasted into the middle of a line in Pcode.app.
        #expect(SentMessage("Make \(image), the first, blue").text == "Make Image, the first, blue")
        let spaced = SentMessage("\"/Users/a b/state/pcode/pastes/file-0123456789ab-a.pdf\"")
        #expect(spaced.text.isEmpty && spaced.files.map(\.name) == ["a.pdf"])
        // Any other path is part of what was said.
        #expect(SentMessage("Read /tmp/a.png\n\nplease").text == "Read /tmp/a.png\n\nplease")
    }

    @Test func aPhotoIsMadeSmallerAndAScreenshotIsSentAsItIs() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 1500), format: format).image {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 3000, height: 1500))
        }
        let png = try #require(picture.pngData()), jpeg = try #require(picture.jpegData(compressionQuality: 1))
        let screenshot = try Attachment(name: "a.png", data: png, limit: 1_000_000)
        #expect(screenshot.data == png && screenshot.name == "a.png" && screenshot.thumbnail != nil)
        let photo = try Attachment(name: "b.heic", data: jpeg, limit: 1_000_000)
        #expect(UIImage(data: photo.data)?.size == CGSize(width: 2000, height: 1000) && photo.name == "b.jpg")
        let text = try Attachment(name: "c.txt", data: Data("hello".utf8), limit: 5)
        #expect(text.thumbnail == nil && text.data.count == 5)
        #expect(throws: Attachment.Problem.self) { try Attachment(name: "c.txt", data: text.data, limit: 4) }
        #expect(throws: Attachment.Problem.self) { try Attachment(name: "c.txt", data: Data(), limit: 4) }
    }

    @MainActor @Test func pastingAPictureLeavesTheSelectionAndDraftAlone() throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let view = MessageTextView()
        view.pasteboard = board
        view.text = "my draft"
        let selection = NSRange(location: 3, length: 5)
        view.selectedRange = selection
        var pasted: Data?
        view.pasteImage = { pasted = AttachmentInput.picture(on: $0)?.data }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData {
            $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        board.setData(png, forPasteboardType: "public.png")
        #expect(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        view.paste(nil)
        #expect(pasted == png)
        #expect(view.text == "my draft")
        #expect(view.selectedRange == selection)
    }

    @MainActor @Test func aCopiedPictureIsPastedAsItWasCopied() throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "not a picture"
        #expect(AttachmentInput.picture(on: board) == nil)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
        let jpeg = try #require(picture.jpegData(compressionQuality: 1))
        board.setData(jpeg, forPasteboardType: "public.jpeg")
        #expect(board.hasImages)
        #expect(AttachmentInput.picture(on: board)?.data == jpeg)
        board.image = picture
        #expect(AttachmentInput.picture(on: board)?.name == "Pasted image.png")
    }

    private func changes(_ state: String, pulls: String = "") throws -> Changes {
        guard case .changes(_, let changes) = try decode("""
            {"type": "changes", "session": "s", "added": 1240, "removed": 8, "count": 3, "state": "\(state)",
             "base": "main", "pulls": [\(pulls)],
             "files": [{"id": "f", "path": "src/a.py", "kind": "added", "added": 4, "removed": 0}]}
            """) else { throw CancellationError() }
        return changes
    }

    private func pull(_ state: String, checks: String = "", own: Bool = true) -> String {
        """
        {"repo": "o/r", "number": 7, "url": "https://github.com/o/r/pull/7", "title": "Fix",
         "state": "\(state)", "draft": false, "checks": "\(checks)", "own": \(own)}
        """
    }

    @Test func whereChangesStandIsWhatPcodeAppSays() throws {
        #expect(try changes("merged").status(isWorking: false)?.text == "Merged into main")
        #expect(try changes("").status(isWorking: false) == nil)
        // The branch's pull request says more, but not of what isn't committed.
        let open = pull("OPEN", checks: "failed")
        #expect(try changes("unmerged", pulls: open).status(isWorking: false)?.text == "#7 checks failed")
        #expect(try changes("uncommitted", pulls: open).status(isWorking: false)?.text == "Uncommitted changes")
        // One it only made says nothing of these changes.
        #expect(try changes("unmerged", pulls: pull("MERGED", own: false)).status(isWorking: false)?.tone == .neutral)
        // While it works, files are uncommitted all the time, and a merge is of what came before.
        #expect(try changes("uncommitted").status(isWorking: true) == nil)
        #expect(try changes("uncommitted", pulls: pull("MERGED")).status(isWorking: true) == nil)
        #expect(try changes("unmerged").status(isWorking: true) == nil)
        #expect(try changes("merged").status(isWorking: true)?.tone == .good)
        #expect([999, 1240, 9940, 9960, 12_600].map(Changes.compact) == ["999", "1.2k", "9.9k", "10k", "13k"])
    }

    /// `ci` as `commit_ci.py` prints it.
    private func pushed(_ ci: String, state: String = "merged") throws -> ServerMessage {
        try decode("""
            {"type": "changes", "session": "s", "added": 1, "removed": 0, "count": 1, "state": "\(state)",
             "base": "main", "files": [], "pulls": [], "ci": \(ci)}
            """)
    }

    private func ci(_ state: String) -> String {
        let ended = state == "running" ? "" : Date().addingTimeInterval(-60).formatted(.iso8601)
        return """
            {"sha": "dc34fc700bfb358e491c7cf9ea8d7065c5dd64e8", "state": "\(state)", "passed": 1, "running": 1,
             "cancelled": 0, "failed": 0, "total": 2, "failing": [], "failingURL": "https://github.com/a/b",
             "url": "https://github.com/a/b", "finishedAt": "\(ended)"}
            """
    }

    @Test func ciOnPushedWorkIsSaidUnderTheAnswerUntilTheNextTurn() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try pushed(ci("running")))
        #expect(transcript.ciLine?.title == "CI is running on dc34fc7")
        #expect(transcript.changes?.status(isWorking: false)?.text == "CI running")
        transcript.apply(try pushed(ci("failed")))
        let failed = try #require(transcript.changes?.status(isWorking: false))
        #expect(failed.text == "CI failed" && failed.tone == .bad)
        // Asked again after a connection lost, or about a newer push with no checks yet.
        transcript.apply(try pushed("null"))
        #expect(transcript.ciLine?.state == .failed)
        #expect(transcript.changes?.status(isWorking: false)?.text == "Merged into main")
        transcript.apply(.status(session: "s", working: true, queued: []))
        #expect(transcript.ciLine == nil)
    }

    @Test func ciIsNotAboutWorkThatIsNotMerged() throws {
        guard case .changes(_, let changes) = try pushed(ci("failed"), state: "uncommitted") else {
            throw CancellationError()
        }
        #expect(changes.status(isWorking: false)?.text == "Uncommitted changes")
        // A state this app doesn't know leaves the rest of the message.
        guard case .changes(_, let unknown) = try pushed(ci("paused")) else { Issue.record("no changes"); return }
        #expect(unknown.ci == nil && unknown.count == 1)
    }

    @Test func aDiffIsReadByLine() throws {
        let lines = DiffLine.lines("rename from a\n@@ -161,7 +162,7 @@ def f():\n x\n--- y\n+字\n\n@@ -1 +1 @@\n-a")
        #expect(lines.map(\.kind) == [.note, .hunk, .context, .removed, .added, .context, .hunk, .removed])
        #expect(lines[1].text == "Line 162  def f():" && lines[6].text == "Line 1")
        #expect(lines[4].columns == 3)
        #expect(lines.map(\.number) == [nil, nil, 162, 162, 163, 164, nil, 1])
        // A last line without a newline is said so between the old one and the new.
        let unended = DiffLine.lines("@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b")
        #expect(unended.map(\.kind) == [.hunk, .removed, .note, .added] && unended.map(\.number) == [nil, 1, nil, 1])
        #expect(DiffLine.lines("").isEmpty)
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "", "patch": "@@", "cut": true}"#)
            == .done(tag: "t", error: "", session: nil, diff: .init(patch: "@@", cut: true)))
    }

    @Test func tappedLinesOfADiffAreQuoted() throws {
        let lines = DiffLine.lines("@@ -4,3 +4,3 @@\n a\n-b\n+c\n d\n@@ -20 +20 @@\n-x\n+y")
        func picking(_ taps: Int...) -> DiffLine.Picked? {
            taps.reduce(nil) { DiffLine.picking(lines[$1], after: $0, in: lines) }
        }
        func quoted(_ picked: DiffLine.Picked?) -> String? {
            picked?.quote(from: lines, path: "a.py").map { $0.source.text(around: $0.code) }
        }
        #expect(quoted(picking(3)) == "a.py:5\n+c")
        // The next tap goes as far as that line, either way, always from the first.
        #expect(quoted(picking(2, 4)) == "a.py:5-6\n-b\n+c\n d")
        #expect(quoted(picking(3, 4, 1)) == "a.py:4-5\n a\n-b\n+c")
        // Removed lines alone have the numbers they had.
        #expect(quoted(picking(2)) == "a.py:5\n-b")
        // Another part of the diff starts over, and what isn't a line of the file changes nothing.
        #expect(quoted(picking(1, 7)) == "a.py:20\n+y")
        #expect(picking(3, 5) == picking(3) && picking(3) != nil)
        #expect(picking(3, 3) == nil && picking(5) == nil)
    }

    @MainActor @Test func aMessageLeavesTheBoxAtOnceAndCanBeTakenBack() throws {
        let gateway = Gateway(machines: Machines(defaults: try #require(UserDefaults(suiteName: UUID().uuidString))))
        gateway.drafts["s"] = "first"
        gateway.sendDraft(to: "s")
        gateway.drafts["s"] = "second"
        gateway.sendDraft(to: "s")
        // With no connection both wait, in order.
        #expect(gateway.drafts["s"] == "")
        #expect(gateway.outgoing(to: "s").map(\.text) == ["first", "second"])
        #expect(gateway.outgoing(to: "s").allSatisfy { $0.state == .waiting })
        gateway.drafts["s"] = "typed since"
        gateway.edit(gateway.outgoing(to: "s")[0], to: "s")
        #expect(gateway.drafts["s"] == "first\n\ntyped since")
        #expect(gateway.outgoing(to: "s").map(\.text) == ["second"])
    }

    @Test func aSentMessageIsNotShownTwice() throws {
        var item = Outgoing(text: "again", files: [], server: nil)
        var transcript = Transcript(session: "s")
        transcript.apply(try decode(#"{"type": "transcript", "session": "s", "truncated": false, "rows": [{"id": "r0", "kind": "prompt", "text": "again"}]}"#))
        #expect(!item.isShown(in: transcript))
        (item.message, item.shownBefore) = ("again\n", transcript.count(of: "again\n"))
        // Said before, so that one is not it.
        #expect(item.shownBefore == 1 && !item.isShown(in: transcript))
        transcript.apply(try decode(#"{"type": "status", "session": "s", "working": true, "queued": ["again"]}"#))
        #expect(item.isShown(in: transcript) && !item.isShown(in: nil))
        // Not open when it went: an older one just like it must not hide that this one failed.
        item.shownBefore = nil
        #expect(!item.isShown(in: transcript))
    }

    @Test func aMacSaysWhetherItTakesFiles() throws {
        #expect(try decode(#"{"type": "hello", "version": 2, "upload_limit": 9}"#) == .hello(version: 2, uploadLimit: 9))
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "", "file": "~/a.png"}"#)
            == .done(tag: "t", error: "", session: nil, file: "~/a.png"))
    }

    @Test func usageSaysWhatEachPlanHasLeft() throws {
        func decode(_ text: String) throws -> ServerMessage {
            try JSONDecoder().decode(ServerMessage.self, from: Data(text.utf8))
        }
        #expect(try decode(#"{"type": "hello", "version": 2, "usage": true}"#) == .hello(version: 2, usage: true))
        #expect(try decode(#"{"type": "hello", "version": 2, "read_sync": true}"#) == .hello(version: 2, readSync: true))
        #expect(try decode(#"{"type": "hello", "version": 2, "pin_sync": true}"#) == .hello(version: 2, pinSync: true))
        #expect(try decode(#"{"type": "hello", "version": 2, "done_sync": true}"#) == .hello(version: 2, doneSync: true))
        #expect(try decode(#"{"type": "hello", "version": 2, "reports": true}"#) == .hello(version: 2, reports: true))
        #expect(try decode(#"{"type": "hello", "version": 2, "options": true}"#) == .hello(version: 2, options: true))
        #expect(try decode(#"{"type": "hello", "version": 2}"#) == .hello(version: 2))
        // As `plan_usage` in `src/pcode/auto_model.py` writes it.
        let message = try decode(#"""
            {"type": "done", "tag": "t", "error": "", "plans": [
              {"provider": "claude", "name": "Claude", "at": 100.5, "error": "", "groups": [], "windows":
                [{"key": "5h", "label": "5h", "used_percent": 24, "reset_at": 9000.0},
                 {"key": "extra_usage", "label": "extra", "used_percent": 50,
                  "used_amount": 5.0, "limit_amount": 10.0, "currency": "USD"}]},
              {"provider": "grok", "name": "Grok", "at": 0, "error": "No answer.", "windows": [], "groups": []},
              {"provider": "openai-codex", "name": "ChatGPT", "at": 200, "error": "", "windows": [], "groups": [],
               "manage_url": "https://chatgpt.com/#settings/Usage",
               "manage_hint": "Or run codex login for live meters"}]}
            """#)
        guard case .done(_, _, _, _, _, _, _, let plans?, _, let profile, let profiles, _, _, _) = message else {
            Issue.record("no plans"); return
        }
        #expect(plans.map(\.name) == ["Claude", "Grok", "ChatGPT"])
        #expect(plans[0].windows.map { $0.titleBarValue(verbose: true) } == ["24%", "$5/$10"])
        #expect(plans[0].readAt == Date(timeIntervalSince1970: 100.5) && plans[1].readAt == nil)
        #expect(plans[0].manageURL == nil && plans[0].manageHint == nil)
        #expect(plans[2].manageURL == URL(string: "https://chatgpt.com/#settings/Usage"))
        #expect(plans[2].manageHint == "Or run codex login for live meters")
        #expect(plans[2].displayManageHint == "Or run codex login for live meters on your Mac")
        #expect(profile == nil && profiles == nil)

        // Non-HTTPS or empty manage_url values never break decoding and are ignored.
        let badLink = try decode(#"""
            {"type": "done", "tag": "t", "error": "", "plans": [
              {"provider": "openai-codex", "name": "ChatGPT", "at": 0, "error": "", "windows": [], "groups": [],
               "manage_url": "http://chatgpt.com/#settings/Usage", "manage_hint": "   "}]}
            """#)
        guard case .done(_, _, _, _, _, _, _, let badPlans?, _, _, _, _, _, _) = badLink else {
            Issue.record("no badLink plans"); return
        }
        #expect(badPlans.first?.manageURL == nil && badPlans.first?.manageHint == nil)

        // Newer servers also include the canonical profile ID and available profiles.
        let withProfiles = try decode(#"""
            {"type": "done", "tag": "t", "error": "", "profile": "DEF",
             "profiles": [{"id": "DEF", "name": "Default"}, {"id": "WORK", "name": "Work"}],
             "plans": []}
            """#)
        guard case .done(_, _, _, _, _, _, _, let emptyPlans?, _, let returnedProfile, let returnedProfiles, _, _, _) = withProfiles else {
            Issue.record("no profile payload"); return
        }
        #expect(emptyPlans.isEmpty && returnedProfile == "DEF")
        #expect(returnedProfiles == [UsageProfile(id: "DEF", name: "Default"), UsageProfile(id: "WORK", name: "Work")])
    }

    @MainActor @Test func usageCachesPlansPerProfileAndReconcilesRemovedProfiles() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = Gateway(machines: Machines(defaults: defaults), defaults: defaults)
        let defaultProfile = UsageProfile(id: "DEF", name: "Default")
        let workProfile = UsageProfile(id: "WORK", name: "Work")
        let defaultPlan = UsagePlan(provider: "claude", name: "Claude", at: 10, error: "", windows: [], groups: [])
        let workPlan = UsagePlan(provider: "grok", name: "Grok", at: 20, error: "", windows: [], groups: [])

        // Initial unqualified response discovers profiles without bumping selection version.
        let initialError = gateway.applyUsageReply(
            Gateway.Reply(plans: [defaultPlan], profile: "DEF", profiles: [defaultProfile, workProfile]),
            requested: nil)
        #expect(initialError == nil)
        #expect(gateway.usageProfiles == [defaultProfile, workProfile])
        #expect(gateway.selectedUsageProfile == "DEF" && gateway.usageSelectionVersion == 0)
        #expect(gateway.plans == [defaultPlan] && gateway.hasLoadedUsage(for: "DEF"))
        #expect(!gateway.hasLoadedUsage(for: "WORK"))

        // Switching profile shows its empty uncached state until its own reply arrives.
        gateway.selectUsageProfile("WORK")
        #expect(gateway.selectedUsageProfile == "WORK" && gateway.usageSelectionVersion == 1)
        #expect(gateway.plans.isEmpty && !gateway.hasLoadedUsage(for: "WORK"))

        // A mismatched reply for another profile is ignored.
        #expect(gateway.applyUsageReply(
            Gateway.Reply(plans: [defaultPlan], profile: "DEF", profiles: [defaultProfile, workProfile]),
            requested: "WORK") == nil)
        #expect(gateway.plans.isEmpty && !gateway.hasLoadedUsage(for: "WORK"))

        // Work's reply populates only Work's bucket; switching back keeps Default cached.
        #expect(gateway.applyUsageReply(
            Gateway.Reply(plans: [workPlan], profile: "WORK", profiles: [defaultProfile, workProfile]),
            requested: "WORK") == nil)
        #expect(gateway.plans == [workPlan] && gateway.hasLoadedUsage(for: "WORK"))

        // A non-deleted error (e.g. direnv failure) preserves cached plans and reports the error.
        let direnvError = gateway.applyUsageReply(
            Gateway.Reply(error: "env failed", plans: [], profile: "WORK", profiles: [defaultProfile, workProfile]),
            requested: "WORK")
        #expect(direnvError == "env failed" && gateway.plans == [workPlan])

        // A dropped connection reports the drop without touching cached plans or profiles.
        #expect(gateway.applyUsageReply(Gateway.Reply(wasDropped: true), requested: "WORK") == "The connection dropped.")
        #expect(gateway.plans == [workPlan] && gateway.usageProfiles == [defaultProfile, workProfile])

        // An error-only reply lacking profile metadata does not wipe profiles or bump selection.
        let versionBeforeError = gateway.usageSelectionVersion
        let bareError = gateway.applyUsageReply(
            Gateway.Reply(error: "Your Mac could not read your usage.", plans: []),
            requested: "WORK")
        #expect(bareError == "Your Mac could not read your usage.")
        #expect(gateway.usageProfiles == [defaultProfile, workProfile])
        #expect(gateway.selectedUsageProfile == "WORK" && gateway.usageSelectionVersion == versionBeforeError)
        #expect(gateway.plans == [workPlan])

        gateway.selectUsageProfile("DEF")
        #expect(gateway.plans == [defaultPlan])

        // Empty-but-loaded profile is distinguished from never-loaded.
        #expect(gateway.applyUsageReply(
            Gateway.Reply(plans: [], profile: "DEF", profiles: [defaultProfile, workProfile]),
            requested: "DEF") == nil)
        #expect(gateway.plans.isEmpty && gateway.hasLoadedUsage(for: "DEF"))

        // If Work is deleted on the Mac, an error with the updated list reconciles back to Default.
        gateway.selectUsageProfile("WORK")
        let versionBeforeDelete = gateway.usageSelectionVersion
        let deleteError = gateway.applyUsageReply(
            Gateway.Reply(
                error: "That profile no longer exists on your Mac.",
                plans: [], profile: "", profiles: [defaultProfile]),
            requested: "WORK")
        #expect(deleteError == nil)
        #expect(gateway.usageProfiles == [defaultProfile])
        #expect(gateway.selectedUsageProfile == "DEF")
        #expect(gateway.usageSelectionVersion == versionBeforeDelete + 1)
        #expect(gateway.hasLoadedUsage(for: "DEF"))

        // Older Mac response (no profile/profiles) never lands under a named selection.
        let legacyError = gateway.applyUsageReply(
            Gateway.Reply(plans: [workPlan], profile: nil, profiles: nil),
            requested: "DEF")
        #expect(legacyError == nil)
        #expect(gateway.usageProfiles.isEmpty && gateway.selectedUsageProfile == nil)
        #expect(gateway.plans == [workPlan])

        // Upgrading from an older Mac to a profile-aware reply migrates cleanly.
        #expect(gateway.applyUsageReply(
            Gateway.Reply(plans: [defaultPlan], profile: "DEF", profiles: [defaultProfile, workProfile]),
            requested: nil) == nil)
        #expect(gateway.selectedUsageProfile == "DEF" && gateway.plans == [defaultPlan])

        // Switching computers clears all usage state.
        gateway.forget()
        #expect(gateway.usageProfiles.isEmpty && gateway.selectedUsageProfile == nil && gateway.plans.isEmpty)
    }

    @MainActor @Test func sessionSectionsPutUnreadAboveRunningThenRead() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = Gateway(machines: Machines(defaults: defaults), defaults: defaults)

        func make(_ id: String, title: String, project: String = "pcode", group: String, state: String = "idle", mark: String? = "1:complete") -> Session {
            Session(
                id: id, title: title, project: project, model: "claude:claude-opus-5-6",
                state: state, unseen: group == "unread", updated: 100, host: nil, group: group, mark: mark)
        }

        let read = make("r1", title: "Already read", group: "read")
        let running = make("run1", title: "Building app", group: "running", state: "working")
        let unread1 = make("u1", title: "Finished first", group: "unread", mark: "2:complete")
        let unread2 = make("u2", title: "Finished second", project: "docs", group: "unread", mark: "3:complete")
        let needs = make("n1", title: "Needs approval", group: "needs", state: "waiting")

        let all = [read, running, unread1, unread2, needs]
        let sections = SessionSection.sections(from: all, group: gateway.group(of:))
        #expect(sections.map(\.group) == [.needs, .unread, .running, .read])
        #expect(sections[1].sessions.map(\.id) == ["u1", "u2"])

        // Filtering omits groups with no matching sessions, and whitespace-only matches all.
        let filtered = SessionSection.sections(from: all, matching: "docs", group: gateway.group(of:))
        #expect(filtered.map(\.group) == [.unread])
        #expect(filtered[0].sessions.map(\.id) == ["u2"])
        #expect(SessionSection.sections(from: all, matching: "   ", group: gateway.group(of:)).map(\.group)
            == [.needs, .unread, .running, .read])
        #expect(SessionSection.sections(from: all, matching: "no-match", group: gateway.group(of:)).isEmpty)

        // Marking an unread session read moves it into Read; marking the last removes Unread.
        gateway.markRead(unread1)
        let afterRead = SessionSection.sections(from: all, group: gateway.group(of:))
        #expect(afterRead.map(\.group) == [.needs, .unread, .running, .read])
        #expect(afterRead[1].sessions.map(\.id) == ["u2"])
        #expect(afterRead[3].sessions.map(\.id) == ["r1", "u1"])

        gateway.markRead(unread2)
        let afterAllRead = SessionSection.sections(from: all, group: gateway.group(of:))
        #expect(afterAllRead.map(\.group) == [.needs, .running, .read])
        #expect(afterAllRead[2].sessions.map(\.id) == ["r1", "u1", "u2"])

        // Saved seen marks persist across a new Gateway instance.
        let reloaded = Gateway(machines: Machines(defaults: defaults), defaults: defaults)
        #expect(reloaded.group(of: unread1) == .read && reloaded.group(of: unread2) == .read)

        // A later turn with a new mark becomes unread again.
        let unread1Next = make("u1", title: "Finished first", group: "unread", mark: "3:complete")
        #expect(reloaded.group(of: unread1Next) == .unread)

        // Failed Needs You can be marked read; waiting Needs You stays in Needs You.
        let failed = make("f1", title: "Failed run", group: "needs", state: "failed", mark: "1:failed:100")
        #expect(reloaded.group(of: failed) == .needs && reloaded.group(of: needs) == .needs)
        reloaded.markRead(failed)
        reloaded.markRead(needs)
        #expect(reloaded.group(of: failed) == .read && reloaded.group(of: needs) == .needs)

        // Older servers without `group` or `mark` still bucket by state and unseen flag.
        let legacyUnread = Session(
            id: "l1", title: "Old unread", project: "pcode", model: "", state: "idle", unseen: true,
            updated: 50, host: nil, group: nil, mark: nil)
        let legacyRunning = Session(
            id: "l2", title: "Old running", project: "pcode", model: "", state: "working", unseen: false,
            updated: 60, host: nil, group: nil, mark: nil)
        let legacyNeeds = Session(
            id: "l3", title: "Old waiting", project: "pcode", model: "", state: "waiting", unseen: false,
            updated: 70, host: nil, group: nil, mark: nil)
        #expect(SessionSection.sections(from: [legacyRunning, legacyUnread, legacyNeeds], group: reloaded.group(of:))
            .map(\.group) == [.needs, .unread, .running])

        // Pinned sessions stay in Pinned whatever their status, sorted by it.
        let pinnedRead = Session(
            id: "p1", title: "Pinned read", project: "pcode", model: "", state: "idle", unseen: false,
            updated: 90, host: nil, group: "read", mark: "1:complete", pinned: true)
        let pinnedUnread = Session(
            id: "p2", title: "Pinned unread", project: "pcode", model: "", state: "idle", unseen: true,
            updated: 95, host: nil, group: "unread", mark: "2:complete", pinned: true)
        let pinnedRunning = Session(
            id: "p3", title: "Pinned running", project: "pcode", model: "", state: "working", unseen: false,
            updated: 99, host: nil, group: "running", mark: "1:running", pinned: true)
        let pinnedNeeds = Session(
            id: "p4", title: "Pinned waiting", project: "pcode", model: "", state: "waiting", unseen: false,
            updated: 98, host: nil, group: "needs", mark: "1:waiting", pinned: true)
        let pinnedSections = SessionSection.sections(
            from: [read, pinnedRead, pinnedRunning, pinnedUnread, pinnedNeeds], group: gateway.group(of:),
            pinnedRank: { gateway.pinnedRank($0) })
        #expect(pinnedSections.map(\.group) == [.pinned, .read])
        #expect(pinnedSections[0].sessions.map(\.id) == ["p4", "p2", "p3", "p1"])
        // While stepping, one just read keeps its place, but not one that is running.
        #expect(gateway.pinnedRank(pinnedRead, asUnread: true) == gateway.pinnedRank(pinnedUnread))
        #expect(gateway.pinnedRank(pinnedRunning, asUnread: true) == gateway.pinnedRank(pinnedRunning))
        // Their rows still show what they are doing.
        #expect([pinnedNeeds, pinnedUnread, pinnedRunning, pinnedRead].map(gateway.look(of:))
            == [.needs, .pinned, .running, .pinned])
        #expect(gateway.isUnread(pinnedUnread) && !gateway.isUnread(pinnedRead))
        #expect(gateway.isPinned(pinnedRunning) && gateway.isPinned(pinnedNeeds))

        // A pinned failed session stops asking for attention once seen, without unread styling.
        let pinnedFailed = Session(
            id: "pf1", title: "Pinned failed", project: "pcode", model: "", state: "failed", unseen: false,
            updated: 97, host: nil, group: "needs", mark: "1:failed:97", pinned: true)
        #expect(reloaded.group(of: pinnedFailed) == .pinned && reloaded.look(of: pinnedFailed) == .needs)
        reloaded.markRead(pinnedFailed)
        #expect(reloaded.look(of: pinnedFailed) == .pinned && !reloaded.isUnread(pinnedFailed))

        // Legacy active sessions with unseen=true are never styled as unread.
        let legacyActiveUnseen = Session(
            id: "la1", title: "Old working", project: "pcode", model: "", state: "working", unseen: true,
            updated: 61, host: nil, group: nil, mark: nil)
        #expect(reloaded.group(of: legacyActiveUnseen) == .running && !reloaded.isUnread(legacyActiveUnseen))
    }

    @Test func aMacSaysWhetherItCanForkAndAnswersCarryTheirTurnID() throws {
        #expect(try decode(#"{"type": "hello", "version": 2, "fork": true}"#) == .hello(version: 2, fork: true))
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "", "session": "s2", "draft": "edit me"}"#)
            == .done(tag: "t", error: "", session: "s2", draft: "edit me"))
        var transcript = Transcript(session: "s")
        transcript.apply(try decode("""
            {"type": "transcript", "session": "s", "truncated": false,
             "rows": [{"id": "r0", "kind": "prompt", "text": "hi"},
                      {"id": "r1", "kind": "answer", "text": "hello", "state": "done", "final": true, "turn": "t1"}]}
            """))
        #expect(transcript.rows[1].turn == "t1")
        guard case .sessions(let sessions, _) = try decode("""
            {"type": "sessions", "sessions": [
             {"id": "s2", "title": "Forked", "project": "p", "model": "m", "state": "idle",
              "unseen": false, "updated": 1, "forked_from": "s1"}]}
            """) else { throw CancellationError() }
        #expect(sessions[0].isFork && sessions[0].forkedFrom == "s1")
    }

    @Test func forkTargetKeepsUnchangedModelAndExcerptsFirstReadableLine() {
        let initial = ModelChoice(model: "team:pair", effort: "high")
        #expect(ForkTarget.modelDelta(from: initial, to: initial) == ModelChoice())
        #expect(ForkTarget.modelDelta(from: initial, to: ModelChoice(model: "team:pair", effort: "low"))
            == ModelChoice(model: "", effort: "low"))
        #expect(ForkTarget.modelDelta(from: initial, to: ModelChoice(model: "team:pair", effort: ""))
            == ModelChoice(model: "", effort: "default"))
        #expect(ForkTarget.modelDelta(from: ModelChoice(model: "team:pair", effort: "default"),
                                      to: ModelChoice(model: "team:pair", effort: "")) == ModelChoice())
        #expect(ForkTarget.modelDelta(from: initial, to: ModelChoice(model: "claude:claude-opus-5-6", effort: ""))
            == ModelChoice(model: "claude:claude-opus-5-6", effort: ""))
        #expect(ForkTarget.excerpt(from: "\n```swift\nlet x = 1\n```\n## Real summary\nMore") == "let x = 1")
        #expect(ForkTarget.excerpt(from: "\n## \n## Heading summary\nBody") == "Heading summary")
        #expect(ForkTarget.excerpt(from: "   \n") == nil)
    }

    @MainActor @Test func editingAPromptPreservesUnsentDraftAndRestoresOnFailure() async throws {
        #expect(try decode(#"{"type": "hello", "version": 2, "edit": true}"#) == .hello(version: 2, edit: true))
        let gateway = Gateway(machines: Machines(defaults: try #require(UserDefaults(suiteName: UUID().uuidString))))
        let quote = try #require(MessageQuote("earlier reply", from: .reply))
        gateway.drafts["s"] = "unsent thought"
        gateway.addQuote(quote, to: "s")

        // Begin edit loads the sent prompt while keeping the original draft safe.
        gateway.beginEdit(turn: "t1", prompt: "old prompt", in: "s")
        #expect(gateway.drafts["s"] == "old prompt")
        #expect(gateway.quotes["s"]?.isEmpty == true)
        #expect(gateway.promptEdit(for: "s")?.turn == "t1")

        // Switching to edit another prompt keeps the true original unsent draft.
        gateway.drafts["s"] = "half edited"
        gateway.beginEdit(turn: "t2", prompt: "second prompt", in: "s")
        #expect(gateway.drafts["s"] == "second prompt")
        #expect(gateway.promptEdit(for: "s")?.savedDraft == "unsent thought")

        // Cancelling restores the original draft and quotes.
        gateway.cancelEdit(in: "s")
        #expect(gateway.promptEdit(for: "s") == nil)
        #expect(gateway.drafts["s"] == "unsent thought")
        #expect(gateway.quotes["s"] == [quote])

        // Submitting while disconnected fails cleanly and restores the edited prompt in edit mode.
        gateway.beginEdit(turn: "t1", prompt: "old prompt", in: "s")
        gateway.drafts["s"] = "revised prompt"
        let ok = await gateway.submitEdit(in: "s")
        #expect(!ok)
        #expect(gateway.promptEdit(for: "s")?.turn == "t1")
        #expect(gateway.drafts["s"] == "revised prompt")
        #expect(gateway.problems["s"] != nil)

        // Taking back a waiting outgoing message cancels an active prompt edit cleanly so the
        // failed outgoing text merges back into the real unsent draft.
        gateway.cancelEdit(in: "s")
        gateway.drafts["s"] = "queued text"
        gateway.sendDraft(to: "s")
        let outgoing = try #require(gateway.outgoing(to: "s").first)
        gateway.drafts["s"] = "new draft"
        gateway.beginEdit(turn: "t1", prompt: "old prompt", in: "s")
        gateway.edit(outgoing, to: "s")
        #expect(gateway.promptEdit(for: "s") == nil)
        #expect(gateway.drafts["s"] == "queued text\n\nnew draft")
    }

    @Test func aNewSessionStartsWithTheLimitThatWasOnScreen() throws {
        let message = try decode(#"""
            {"type": "done", "tag": "t", "error": "", "options":
              {"context": {"limit": 400000, "minimum": 50000, "maximum": 1000000}}}
            """#)
        let options = StartOptions(context: .init(limit: 400_000, minimum: 50_000, maximum: 1_000_000))
        #expect(message == .done(tag: "t", error: "", session: nil, options: options))
        #expect(StartSettings().payload(options) == StartSettings())
        // A limit set for a model with more room.
        let small = StartOptions(context: .init(limit: 200_000, minimum: 50_000, maximum: 200_000))
        #expect(StartSettings(contextLimit: 700_000).payload(small) == StartSettings(contextLimit: 200_000))
        #expect(StartSettings(contextLimit: 700_000).payload(nil) == StartSettings(contextLimit: 700_000))
        let unknown = try decode(#"{"type": "done", "tag": "t", "error": "", "options": {"context": null}}"#)
        let named = try decode(#"""
            {"type": "done", "tag": "t", "error": "", "options":
              {"model": "claude:claude-opus-5-6", "effort": "high", "context": null}}
            """#)
        let usual = StartOptions(model: "claude:claude-opus-5-6", effort: "high", context: nil)
        #expect(named == .done(tag: "t", error: "", session: nil, options: usual))
        #expect(ModelChoice().filled(from: usual) == ModelChoice(model: "claude:claude-opus-5-6", effort: "high"))
        #expect(ModelChoice(effort: "low").filled(from: usual)
            == ModelChoice(model: "claude:claude-opus-5-6", effort: "low"))
        #expect(ModelChoice(model: "auto").filled(from: nil) == ModelChoice(model: "auto"))
        #expect(unknown == .done(tag: "t", error: "", session: nil, options: StartOptions(context: nil)))
    }
}
