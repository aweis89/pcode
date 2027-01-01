import Foundation
import SwiftUI
import Testing
import UIKit
@testable import PcodeMobile

@MainActor struct SourceTests {
    private func reference(_ text: String, path: String? = nil, line: Int? = nil, end: Int? = nil) -> SourceReference {
        SourceReference(text: text, path: path ?? text, line: line, end: end)
    }

    /// The words that lead to a file, and which.
    private func links(in markdown: String, to references: [SourceReference]) -> [String: String] {
        let text = SourceLinks(references).applied(to: MarkdownText.inline(markdown))
        return text.runs.reduce(into: [:]) { found, run in
            guard let url = run.link else { return }
            found[String(text[run.range].characters), default: ""] = SourceReference(url: url).map {
                "\($0.path) \($0.line ?? 0)"
            } ?? url.absoluteString
        }
    }

    @Test func namesBecomeLinksWhereTheyAreWhole() {
        let known = [reference("a.py"), reference("src/a.py:3", path: "src/a.py", line: 3), reference("src/a.py")]
        #expect(links(in: "See `src/a.py:3`, then src/a.py.", to: known) == ["src/a.py:3": "src/a.py 3", "src/a.py": "src/a.py 0"])
        #expect(links(in: "a.pyc, xa.py, a.py.bak, lib/a.py, a.py/b and a.py:9", to: known).isEmpty)
        #expect(links(in: "(a.py) a.py: yes", to: known) == ["a.py": "a.py 0"])
        #expect(links(in: "nothing", to: known).isEmpty)
    }

    @Test func markdownLinksLeadToTheFileAndOthersStay() {
        let known = [reference("src/a.py#L3", path: "src/a.py", line: 3), reference("a.py:7", path: "a.py", line: 7)]
        #expect(links(in: "[the code](src/a.py#L3) [it](a.py:7) [site](https://example.com/a.py:7)", to: known) == [
            "the code": "src/a.py 3", "it": "a.py 7", "site": "https://example.com/a.py:7",
        ])
    }

    @Test func aReferenceSurvivesBeingALink() throws {
        let odd = SourceReference(text: "x", path: "src/a b&c=d#é%20.py", line: 3, end: 9, at: 1796352868.25)
        let back = try #require(SourceReference(url: odd.url))
        #expect(back.path == odd.path && back.line == 3 && back.end == 9 && back.at == odd.at)
        #expect(SourceReference(url: URL(string: "https://example.com/?path=a")!) == nil)
    }

    @Test func aLineThatMakesNoSenseCostsOnlyItself() throws {
        let json = #"{"id":"r0","kind":"answer","text":"a","sources":[{"text":"a","path":"a","line":99999999999999999999}]}"#
        let row = try JSONDecoder().decode(Row.self, from: Data(json.utf8))
        #expect(row.sources == [reference("a")])
    }

    @Test func onlyStepsThatOpenTheSameLinesAreToldOnce() {
        func read(_ id: String, _ line: Int?, at: Double) -> Row {
            var source = reference("a.py", line: line)
            source.at = at
            return Row(id: id, kind: "tool", text: "a.py", state: "done", label: "Read a.py", sources: [source])
        }
        let work = Work(id: "w", steps: [read("1", 3, at: 1), read("2", 3, at: 2), read("3", 40, at: 3)])
        #expect(work.listed.map(\.times) == [2, 1])
    }

    @Test func linesStayInsideTheFile() {
        #expect(reference("a", line: 3, end: 9).lines(of: 20) == 3...9)
        #expect(reference("a", line: 3, end: 99).lines(of: 20) == 3...20)
        #expect(reference("a", line: 9, end: 3).lines(of: 20) == 9...9)
        #expect(reference("a", line: 30).lines(of: 20) == nil)
        #expect(reference("a", line: 0).lines(of: 20) == nil)
        #expect(reference("a").lines(of: 20) == nil)
    }

    @Test func aFileThatChangedOrMovedSaysSo() {
        func file(modified: Double, moved: Bool = false) -> SourceFile {
            SourceFile(info: SourceInfo(stamp: "1", name: "a", modified: modified, moved: moved), text: "")
        }
        var named = reference("a", line: 3)
        named.at = 100
        #expect(file(modified: 50).caveat(for: named) == nil)
        #expect(file(modified: 500).caveat(for: named)?.contains("changed") == true)
        #expect(file(modified: 50, moved: true).caveat(for: named)?.contains("main checkout") == true)
        named.line = nil
        #expect(file(modified: 500).caveat(for: named) == nil)
    }

    @Test func aQuoteSaysWhereItIsFrom() throws {
        let one = SourceQuote(path: "src/a.py", lines: 3...3), more = SourceQuote(path: "src/a.py", lines: 3...5)
        #expect(one.text(around: "x = 1") == "src/a.py:3\nx = 1" && one.label == "Line 3")
        #expect(more.text(around: "x") == "src/a.py:3-5\nx" && more.label == "Lines 3–5")
        let quote = try #require(MessageQuote(one.text(around: "x = 1"), from: .file))
        let sent = MessageQuote.prompt("Why?", about: [quote])
        #expect(sent == "Why?\n\n> From a file in the project:\n>\n> src/a.py:3\n> x = 1")
        #expect(PromptQuote.parts(of: sent)?.count == 2)
    }

    private func words(_ text: String, _ spans: [CodeColors.Span]) -> [String: CodeKind] {
        spans.reduce(into: [:]) { $0[(text as NSString).substring(with: $1.range)] = $1.kind }
    }

    @Test func theMacsColorsAreUnpacked() {
        let text = "😀 = 'a' # b"
        let spans = CodeColors.unpacked([5, 3, 1, 1, 3, 2], length: text.utf16.count)
        #expect(words(text, spans) == ["'a'": .string, "# b": .comment])
        // One of a kind this app doesn't know is skipped, and what makes no sense ends it.
        #expect(CodeColors.unpacked([0, 2, 99, 1, 2, 0], length: 9) == [.init(range: NSRange(location: 3, length: 2), kind: .keyword)])
        for bad in [[0, 20, 0], [-1, 2, 0], [20, 1, 0], [0, 0, 0], [0, Int.max, 0], [Int.max, 1, 0], [1, 2]] {
            #expect(CodeColors.unpacked(bad, length: 9).isEmpty)
        }
    }

    @Test func aDiffHasTheColorsTheMacSends() throws {
        let json = #"{"type":"done","tag":"t","error":"","patch":"@@ -1 +1 @@\n+let a = 1","cut":false,"colors":[[],[1,3,0]]}"#
        guard case .done(_, _, _, _, let diff?, _, _, _, _, _, _, _, _, _) = try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
        else { throw CocoaError(.coderInvalidValue) }
        let lines = DiffLine.lines(diff.patch)
        #expect(lines[0].colored(diff.colors[0]) == nil)
        let text = try #require(lines[1].colored(diff.colors[1]))
        #expect(String(text.characters) == "+let a = 1")
        let colors = text.runs.compactMap { run in
            run.swiftUI.foregroundColor.map { (String(text[run.range].characters), $0) }
        }
        #expect(colors.count == 1 && colors.first?.0 == "let" && colors.first?.1 == Color(uiColor: CodeKind.keyword.color))
    }

    @Test func aBlockOfCodeHasColorsThatStayAsItGrows() async throws {
        let text = "let 字 = \"😀 b\" // c"
        let colors = try #require(await CodeColorer.shared.colors(of: text, in: "swift"))
        let found = words(text, colors.spans)
        #expect(found["let"] == .keyword && found["\"😀 b\""] == .string && found["// c"] == .comment)
        #expect(CodeColors.known(of: text, in: "swift") == colors && CodeColors.known(of: text, in: "go") == nil)
        #expect(colors.spans(for: text + "\nmore") == colors.spans)
        #expect(colors.spans(for: "something else").isEmpty)
        // Folded, or without the start of the line that closes it.
        let less = String(text.prefix(12))
        #expect(words(less, colors.spans(for: less))["let"] == .keyword)
        #expect(colors.spans(for: less).allSatisfy { $0.range.upperBound <= less.utf16.count })
        #expect(await CodeColorer.shared.colors(of: "", in: "swift")?.spans.isEmpty == true)
    }

    @Test(arguments: [
        ("kt", "fun a() = 1"), ("Scala", "def a = 1"), ("dockerfile", "FROM a"), ("c#", "class A { }"), ("golang", "func a() {}"),
        ("postgresql", "SELECT a FROM b"), ("console", "if true; then ls; fi"), ("jsonc", "{\"a\": 1}"), ("php", "return 'a';"),
        ("lua", "local a = 1"), ("scss", "a { color: red; }"), ("ex", "def a do 1 end"), ("py", "def a(): return 1"), ("tsx", "const a = <b/>"),
    ]) func blocksInManyLanguagesHaveColors(_ name: String, _ text: String) async {
        #expect(await CodeColorer.shared.colors(of: text, in: PrismLanguage.named(name))?.spans.isEmpty == false, "\(name)")
    }

    @Test func outputStaysPlain() async {
        for name in ["", "text", "unheard"] {
            #expect(await CodeColorer.shared.colors(of: "def a(): 1", in: PrismLanguage.named(name))?.spans.isEmpty == true)
        }
    }

    @Test func colorsComingLaterKeepWhatIsSelected() {
        let view = UITextView()
        let coordinator = TranscriptText.Coordinator()
        coordinator.apply(NSAttributedString(string: "let a"), to: view)
        view.selectedRange = NSRange(location: 1, length: 2)
        coordinator.apply(NSAttributedString(string: "let a", attributes: [.foregroundColor: UIColor.red]), to: view)
        #expect(view.selectedRange == NSRange(location: 1, length: 2))
    }

    @Test func linesAndWidthOfAFile() throws {
        let source = ParsedSource("ab\n\tc\r\n字字字字字\n", colors: [0, 2, 0], size: 13)
        #expect(source.lineCount == 4)
        #expect([0, 2, 3, 6, 7, 13].map(source.line(at:)) == [1, 1, 2, 2, 3, 4])
        #expect(source.range(of: 2...2) == NSRange(location: 3, length: 4))
        #expect(source.range(of: 4...4) == NSRange(location: 13, length: 0) && source.range(of: 5...5) == nil)
        let advance = ("0" as NSString).size(withAttributes: [.font: source.font]).width
        #expect(abs(source.width - 11 * advance) <= 1)
        #expect(source.text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == CodeKind.keyword.color)
        #expect(ParsedSource("", colors: [], size: 13).lineCount == 1)
    }

    private func reader(_ source: ParsedSource, wraps: Bool = false, at lines: ClosedRange<Int>? = nil) throws
        -> (view: SourceTextView, model: SourceReaderModel, window: UIWindow) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let model = SourceReaderModel()
        let view = SourceTextView(model: model)
        view.frame = window.bounds
        window.addSubview(view)
        window.isHidden = false
        view.setWraps(wraps)
        view.show(source, at: lines)
        view.layoutIfNeeded()
        return (view, model, window)
    }

    @Test(arguments: [false, true]) func aDeepLineIsCentered(wraps: Bool) async throws {
        let text = (1...5000).map { "let value\($0) = \"" + String(repeating: "word ", count: $0 % 40) + "\"" }.joined(separator: "\n")
        let source = await ParsedSource.make(text, colors: [], size: 13)
        let (view, model, window) = try reader(source, wraps: wraps, at: 4000...4002)
        defer { window.isHidden = true }
        let location = try #require(source.range(of: 4000...4000)).location
        let caret = view.text.caretRect(for: try #require(view.text.position(from: view.text.beginningOfDocument, offset: location)))
        let inset = view.text.contentInset
        let middle = inset.top + (view.text.bounds.height - inset.top - inset.bottom) / 2
        #expect(abs(caret.midY - view.text.contentOffset.y - middle) < 20, "\(wraps)")
        // The end stays at the bottom.
        let (end, _, other) = try reader(source, wraps: wraps, at: 5000...5000)
        defer { other.isHidden = true }
        let bottom = end.text.contentOffset.y + end.text.bounds.height - end.text.contentInset.bottom
        #expect(abs(end.text.caretRect(for: end.text.endOfDocument).maxY + 8 - bottom) < 20, "\(wraps)")
        #expect(view.text(of: 4000...4000) == text.components(separatedBy: "\n")[3999] + "\n")
        #expect((view.text.bounds.width > view.sideways.bounds.width) == !wraps)
        view.text.selectedRange = NSRange(location: location, length: 9)
        #expect(model.selection == .init(text: "let value", lines: 4000...4000))
        view.text.selectedRange = NSRange(location: location, length: 0)
        #expect(model.selection == nil)
    }

    @Test func findGoesToAMatchAndMarksIt() throws {
        let far = String(repeating: "x ", count: 90) + "needle\n"
        let text = "needle\n" + String(repeating: "line\n", count: 400) + far + String(repeating: "line\n", count: 400)
        let (view, _, window) = try reader(ParsedSource(text, colors: [], size: 13))
        defer { window.isHidden = true }
        let places = SearchedSource.matches(of: "needle", in: text, options: UITextSearchOptions())
        #expect(places.count == 2)
        view.show(places[1], animated: false)
        #expect(view.sideways.contentOffset.x > 500)
        #expect(view.shownLines().contains { $0.line == 402 })
        // What is in view already doesn't move.
        let before = view.text.contentOffset
        view.show(places[1], animated: false)
        #expect(view.text.contentOffset == before)
        view.show(places[0], animated: false)
        #expect(view.sideways.contentOffset.x == 0 && view.shownLines().first?.line == 1)

        let searched = SearchedSource(view: view)
        view.show(places[1], animated: false)
        let from = try #require(searched.selectedTextRange)
        let offset = view.text.offset(from: view.text.beginningOfDocument, to: from.start)
        #expect(offset > places[0].location && offset <= places[1].location)
        view.show(places[0], animated: false)
        let start = view.text.beginningOfDocument
        let end = try #require(view.text.position(from: start, offset: 6))
        let range = try #require(view.text.textRange(from: start, to: end))
        searched.decorate(foundTextRange: range, document: nil, usingStyle: .found)
        #expect(Array(view.layout.marks.keys) == [places[0]])
        searched.decorate(foundTextRange: range, document: nil, usingStyle: .normal)
        #expect(view.layout.marks.isEmpty)
        searched.decorate(foundTextRange: range, document: nil, usingStyle: .highlighted)
        searched.clearAllDecoratedFoundText()
        #expect(view.layout.marks.isEmpty)
    }

    @Test func voiceOverReadsTheLinesThatShow() throws {
        let text = (1...3000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let (view, _, window) = try reader(ParsedSource(text, colors: [], size: 13), at: 1500...1500)
        defer { window.isHidden = true }
        let first = try #require(view.accessibilityElements as? [UIAccessibilityElement])
        #expect((30...80).contains(first.count) && first.contains { $0.accessibilityLabel == "1500, line 1500" })
        let again = try #require(view.accessibilityElements as? [UIAccessibilityElement])
        #expect(zip(first, again).allSatisfy { $0 === $1 })
        #expect(view.accessibilityScroll(.up))
        #expect(view.shownLines().first.map { $0.line > 1500 } == true)
        // The line after the last line break.
        let (end, _, other) = try reader(ParsedSource("a\n", colors: [], size: 13))
        defer { other.isHidden = true }
        #expect((end.accessibilityElements as? [UIAccessibilityElement])?.map(\.accessibilityLabel) == ["1, a", "2, blank"])
    }

    @Test func findSearchesTheText() throws {
        let text = "measured 😀 Measured remeasured measured_by", options = UITextSearchOptions()
        func places(_ query: String) -> [Int] { SearchedSource.matches(of: query, in: text, options: options).map(\.location) }
        #expect(places("measured") == [0, 23, 32])
        #expect(places("nothing").isEmpty)
    }

    @Test func anotherWidthKeepsThePlace() throws {
        let text = (1...900).map { "line \($0) " + String(repeating: "word ", count: 20) }.joined(separator: "\n")
        let (view, _, window) = try reader(ParsedSource(text, colors: [], size: 13), wraps: true, at: 600...600)
        defer { window.isHidden = true }
        let top = try #require(view.topLine)
        view.frame.size.width *= 1.7
        view.layoutIfNeeded()
        #expect(abs(try #require(view.topLine) - top) <= 1)
    }

    @Test func aBlockNobodyWaitsForIsNotKeptAsPlain() async {
        let text = "let never = 1 // asked for"
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await CodeColorer.shared.colors(of: text, in: "swift")
        }
        task.cancel()
        #expect(await task.value == nil)
        #expect(await CodeColorer.shared.colors(of: text, in: "swift")?.spans.isEmpty == false)
    }
}
