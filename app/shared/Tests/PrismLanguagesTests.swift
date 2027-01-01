import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// The languages code blocks are colored in, most of which load once they are used.
struct PrismLanguagesTests {
    private func kinds(_ code: String, _ language: String, in prism: PrismJSRuntime = PrismJSRuntime()) async -> [String: SyntaxToken.Kind] {
        let tokens = await prism.tokenize(code: code, language: PrismLanguage.named(language))
        #expect(tokens.map(\.content).joined() == code, "\(language)")
        return tokens.reduce(into: [:]) { $0[$1.content] = $1.kind }
    }

    @Test(arguments: [
        ("tf", "resource \"a\" \"b\" {\n  c = 1\n}"), ("ini", "[a]\nb = \"c\""), ("cfg", "; why\nb = 1"), ("makefile", "all: a\n\techo $(B)"),
        ("proto", "message A { string b = 1; }"), ("r", "f <- function(x) 1"), ("julia", "function a() 1 end"), ("nix", "{ a = 1; }"),
        ("sol", "contract A { uint b; }"), ("cmake", "set(A 1)"), ("vim", "set number \" why"), ("bat", "echo off"), ("vue", "<p a=\"b\">c</p>"),
        ("erb", "<p><%= 1 %></p>"), ("jinja", "<p>{{ a|b('c') }}</p>"), ("matlab", "a = 'b' % c"), ("fortran", "integer :: a"), ("prolog", "a :- b(1)."),
        ("v", "fn a() { b := 1 }"), ("sv", "module a; endmodule"), ("applescript", "tell application \"A\""), ("editorconfig", "[*]\na = b"),
    ]) func lessCommonOnesLoadWhenUsed(_ language: String, _ code: String) async {
        #expect(await kinds(code, language).values.contains { $0 != .plain }, "\(language)")
    }

    @Test func aTemplateIsColoredWithItsPage() async {
        let found = await kinds("<p class=\"a\"><%= b(1) %></p>", "erb")
        #expect(found["p"] == .tag && found["1"] == .number)
    }

    @Test func oneThatLoadsLaterLeavesTheOthersAlone() async {
        let prism = PrismJSRuntime(), code = "cilk_spawn class New Session { let a = /b.c/i } // d"
        func all() async -> [[SyntaxToken]] {
            var found: [[SyntaxToken]] = []
            for language in ["javascript", "c", "java", "html", "css"] { found.append(await prism.tokenize(code: code, language: language)) }
            return found
        }
        let before = await all()
        for language in ["actionscript", "haxe", "cshtml", "arduino", "objectivec", "t4-cs", "haml", "cilkc", "cilkcpp"] { _ = await kinds(code, language, in: prism) }
        #expect(await all() == before)
    }

    @Test func namesThatAreNoLanguageStayPlain() async {
        for name in ["", "output", "extend", "constructor", "toString", "__proto__"] {
            #expect(await kinds("def a = 1", name).values.allSatisfy { $0 == .plain }, "\(name)")
        }
    }

    @Test func aVeryLongLineStaysPlain() async {
        let code = "a = \"" + String(repeating: "QUJD", count: 15_000) + "\""
        let clock = ContinuousClock(), start = clock.now
        #expect(await kinds(code, "tf") == [code: .plain])
        // It took this pattern seconds.
        #expect(start.duration(to: clock.now) < .seconds(2))
    }

    @Test func filesGoByNameOrEnding() {
        #expect(PrismLanguage.ofFile(named: "Makefile") == "makefile" && PrismLanguage.ofFile(named: "CMakeLists.txt") == "cmake")
        #expect(PrismLanguage.ofFile(named: "a.swift") == nil)
    }
}
