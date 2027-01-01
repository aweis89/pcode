import Foundation
import Runestone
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

    /// The queries come from bundles in the app, which a rename would lose without an error.
    @Test(arguments: SourceLanguage.allCases) func everyLanguageLoads(_ language: SourceLanguage) {
        let samples: [SourceLanguage: String] = [
            .json: "{\"a\": 1}", .yaml: "a: 1", .toml: "a = 1", .css: "a { color: red; }", .html: "<a href=\"b\">c</a>",
            .markdown: "# Title\n\n`code`", .go: "package main", .rust: "fn main() {}", .swift: "let a = 1",
            .c: "int a = 1;", .cpp: "class A { int a = 1; };", .cSharp: "class A { int a = 1; }",
            .java: "class A { int a = 1; }", .lua: "local a = 1", .php: "<?php\nfunction a() { return 1; }",
            .ruby: "def a\n  'b'\nend", .scss: "$a: red;\n.b { color: $a; }", .sql: "SELECT a FROM b WHERE c = 'd';",
            .python: "def a(): return 1", .bash: "if true; then echo \"a\"; fi",
        ]
        let text = samples[language] ?? "const a = 1;"
        let theme = SourceTheme(size: 13)
        let highlighter = StringSyntaxHighlighter(theme: theme, language: language.load())
        let colored = highlighter.syntaxHighlight(text)
        var colors: Set<UIColor> = []
        colored.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: colored.length)) { value, _, _ in
            if let color = value as? UIColor { colors.insert(color) }
        }
        #expect(colors.count > 1, "\(language) is not colored")
    }

    @Test func namesSayTheLanguage() {
        for (name, language) in [
            "a.rb": SourceLanguage.ruby, "Gemfile": .ruby, "a.h": .cpp, "a.cs": .cSharp, "a.SQL": .sql, "a.py": .python,
            ".zshrc": .bash, "Info.plist": .html,
        ] { #expect(SourceLanguage(fileName: name) == language) }
        for (fence, language) in ["c++": SourceLanguage.cpp, "C#": .cSharp, "postgresql": .sql, "ruby": .ruby, "ts": .typeScript] {
            #expect(SourceLanguage(fence: fence) == language)
        }
        #expect(SourceLanguage(fence: "") == nil && SourceLanguage(fence: "text") == nil)
    }

    private func color(of word: String, in text: String, _ spans: [CodeColors.Span]) -> UIColor? {
        let place = (text as NSString).range(of: word)
        return spans.first { NSIntersectionRange($0.range, place) == place }?.color
    }

    @Test func aBlockOfCodeHasColorsThatStayAsItGrows() async throws {
        let theme = SourceTheme(size: 12)
        let text = "let 字 = \"😀 b\" // c"
        let colors = try #require(await CodeColorer.shared.colors(of: text, in: .swift))
        #expect(color(of: "let", in: text, colors.spans) == theme.textColor(for: "keyword"))
        #expect(color(of: "😀 b", in: text, colors.spans) == theme.textColor(for: "string"))
        #expect(color(of: "// c", in: text, colors.spans) == theme.textColor(for: "comment"))
        #expect(CodeColors.known(of: text, in: .swift) == colors && CodeColors.known(of: text, in: .go) == nil)
        #expect(colors.spans(for: text + "\nmore") == colors.spans)
        #expect(colors.spans(for: "something else").isEmpty)
        // Folded, or without the start of the line that closes it.
        let less = String(text.prefix(12))
        #expect(color(of: "let", in: less, colors.spans(for: less)) == theme.textColor(for: "keyword"))
        #expect(colors.spans(for: less).allSatisfy { $0.range.upperBound <= less.utf16.count })
        #expect(await CodeColorer.shared.colors(of: "", in: .swift)?.spans == [])
        let php = try #require(await CodeColorer.shared.colors(of: "return 'a';", in: .php))
        #expect(color(of: "return", in: php.text, php.spans) == theme.textColor(for: "keyword"))
    }

    @Test func eachSideOfADiffHasItsOwnColors() async throws {
        let theme = SourceTheme(size: 12)
        let lines = DiffLine.lines("""
            @@ -1,4 +1,4 @@
             def a():
            -    b = \"""
            +    b = 1
                 return b
            @@ -20,1 +20,2 @@
            +    \"""One
            +    two\"""
            """)
        let colored = try #require(await CodeColorer.shared.colored(lines, in: .python))
        func color(of word: String, in line: Int) throws -> Color? {
            let text = try #require(colored[line])
            return text[try #require(text.range(of: word))].runs.first?.swiftUI.foregroundColor
        }
        func themed(_ name: String) -> Color? { theme.textColor(for: name).map { Color(uiColor: $0) } }
        for (id, text) in colored { #expect(String(text.characters) == lines[id].text) }
        #expect(try color(of: "def", in: 1) == themed("keyword"))
        #expect(try color(of: "1", in: 3) == themed("number"))
        // The quote the old line opens is closed in the new one.
        #expect(try color(of: "return", in: 4) == themed("keyword"))
        #expect(try color(of: "two", in: 7) == themed("string"))
        #expect(colored[0] == nil && colored[5] == nil)
        #expect(await CodeColorer.shared.colored([], in: .python)?.isEmpty == true)
    }

    @Test func linesInBothSidesGetTheColorsTheyHaveNow() async throws {
        let lines = DiffLine.lines("@@ -1,3 +1,2 @@\n-/*\n foo = bar\n-*/\n baz = 1\n+let a = 2")
        let colored = try #require(await CodeColorer.shared.colored(lines, in: .swift))
        #expect(colored[2] == nil, "It was in a comment, and is code now")
        #expect(colored[1] != nil && colored[5] != nil)
    }

    @Test func aStringLeftOpenInLuaDoesNotReachTheNextText() async throws {
        let string = SourceTheme(size: 12).textColor(for: "string")
        for (index, open) in ["local s = 'abc", "local s = [==[ abc", "--[[ abc"].enumerated() {
            _ = await CodeColorer.shared.colors(of: open, in: .lua)
            let text = "local t\(index) = 'x'"
            let colors = try #require(await CodeColorer.shared.colors(of: text, in: .lua))
            #expect(color(of: "x", in: text, colors.spans) == string, "after \(open)")
        }
        // Many at once, as a file that opens while an answer is written.
        let files = (0..<40).map { n in (1...200).map { "local a\($0) = 'x\(n)'" }.joined(separator: "\n") }
        let found = await withTaskGroup(of: Bool.self) { group in
            for file in files {
                group.addTask { await ParsedSource.make(file, fileName: "a.lua", size: 12).lineCount == 200 }
                group.addTask {
                    let spans = await CodeColorer.shared.colors(of: file, in: .lua)?.spans ?? []
                    return spans.count { $0.color == string } >= 200
                }
            }
            var isRight = true
            for await each in group { isRight = isRight && each }
            return isRight
        }
        #expect(found)
    }

    @Test func aLongListInMarkdownIsReadQuickly() async throws {
        let text = (1...500).map { "- Item `\($0)` is **done**" }.joined(separator: "\n")
        _ = await CodeColorer.shared.colors(of: "- a", in: .markdown)
        let start = ContinuousClock.now
        #expect(await CodeColorer.shared.colors(of: text, in: .markdown)?.spans.isEmpty == false)
        // Reading the grammar's queries for each item took over ten times as long.
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func colorsComingLaterKeepWhatIsSelected() {
        let view = UITextView()
        let coordinator = TranscriptText.Coordinator()
        coordinator.apply(NSAttributedString(string: "let a"), to: view)
        view.selectedRange = NSRange(location: 1, length: 2)
        coordinator.apply(NSAttributedString(string: "let a", attributes: [.foregroundColor: UIColor.red]), to: view)
        #expect(view.selectedRange == NSRange(location: 1, length: 2))
    }

    @Test func aDeepLineIsCenteredWrappedOrNot() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let text = (1...5000).map { "let value\($0) = \"" + String(repeating: "word ", count: $0 % 40) + "\"" }.joined(separator: "\n")
        for wraps in [false, true] {
            let source = await ParsedSource.make(text, fileName: "a.swift", size: 13)
            #expect(source.lineCount == 5000)
            let window = UIWindow(windowScene: scene)
            let model = SourceReaderModel()
            let view = SourceTextView(model: model)
            view.frame = window.bounds
            window.addSubview(view)
            window.isHidden = false
            view.setWraps(wraps)
            view.show(source, at: 4000...4002)
            view.layoutIfNeeded()
            let reader = try #require(view.subviews.compactMap { $0 as? TextView }.first)
            let location = try #require(reader.location(at: TextLocation(lineNumber: 3999, column: 0)))
            let caret = reader.caretRect(for: try #require(reader.position(from: reader.beginningOfDocument, offset: location)))
            let middle = caret.midY - reader.contentOffset.y
            #expect(abs(middle - reader.bounds.height / 2) < 60, "\(wraps) \(middle) of \(reader.bounds) in \(view.bounds)")
            #expect(view.text(of: 4000...4000) == text.components(separatedBy: "\n")[3999] + "\n")
            reader.selectedRange = NSRange(location: location, length: 9)
            reader.subviews.forEach { $0.layoutIfNeeded() }
            #expect(model.selection == .init(text: "let value", lines: 4000...4000))
            window.isHidden = true
        }
    }
}
