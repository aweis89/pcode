import AppKit
import Testing
@testable import Pcode

@MainActor struct MarkdownCalloutTests {
    private let theme = TranscriptTheme.make(background: .black, foreground: .white)
    private let typography = Typography.shared.snapshot

    private func rendered(_ markdown: String) throws -> [NSAttributedString] {
        TranscriptMarkdown.parseBlocks(markdown).compactMap { block in
            guard case .prose(let text, let definitions, let indent, _) = block else { return nil }
            return TranscriptMarkdown.attributedString(
                forProse: text, referenceDefinitions: definitions, indent: indent,
                typography: typography, theme: theme)
        }
    }

    private func attribute(_ key: NSAttributedString.Key, of needle: String, in text: NSAttributedString) -> Any? {
        let range = (text.string as NSString).range(of: needle)
        guard range.location != NSNotFound else { return nil }
        return text.attribute(key, at: range.location, effectiveRange: nil)
    }

    @Test(arguments: MarkdownCallout.allCases)
    func namesItsKindInPlaceOfTheMarker(_ kind: MarkdownCallout) throws {
        let text = try #require(try rendered("> [!\(kind.rawValue.uppercased())]\n> Back up **first**.").first)
        #expect(text.string == "\(kind.title)\nBack up first.")
        let color = kind.color(in: theme)
        #expect(attribute(.foregroundColor, of: kind.title, in: text) as? NSColor == color)
        #expect(attribute(.pcodeCalloutColor, of: "Back up", in: text) as? NSColor == color)
        // Its text is the answer's own, not a quote's.
        #expect(attribute(.foregroundColor, of: "Back up", in: text) as? NSColor == theme.prose)
    }

    @Test func whatIsNotOneStaysAQuote() throws {
        for source in ["> [!NOTE]", "> [!NOTE] inline", "> [!DANGER]\n> text", "> `[!NOTE]`\n> text", "> text\n> [!NOTE]"] {
            let text = try #require(try rendered(source).first)
            #expect(text.attribute(.pcodeBlockquoteDepth, at: 0, effectiveRange: nil) as? Int == 1)
            #expect(text.string.contains("[!"))
            #expect(text.attribute(.pcodeCalloutColor, at: 0, effectiveRange: nil) == nil)
        }
        let after = try rendered("> [!TIP]\n> one\n\n> two")
        #expect(after.count == 2)
        #expect(after[1].attribute(.pcodeCalloutColor, at: 0, effectiveRange: nil) == nil)
    }

    @Test func splitAroundCodeItKeepsOneTitleAndItsColour() throws {
        let source = "> [!WARNING]\n> Run:\n>\n> ```sh\n> make reset\n> ```\n>\n> Then check."
        let parts = try rendered(source)
        #expect(parts.map(\.string) == ["Warning\nRun:", "Then check."])
        #expect(parts.allSatisfy { $0.attribute(.pcodeCalloutColor, at: 0, effectiveRange: nil) != nil })
        let code = TranscriptMarkdown.parseBlocks(source).compactMap { block -> MarkdownIndent? in
            if case .codeBlock(_, _, _, _, _, let indent) = block { return indent }
            return nil
        }
        #expect(code.map(\.callout) == [.warning])

        // Only its own first line is a title: a marker after the code stays as written.
        let later = try rendered("> [!NOTE]\n> Run:\n>\n> ```sh\n> make\n> ```\n>\n> > [!TIP]\n> > Use -j.")
        #expect(later.count == 2)
        #expect(later[0].string == "Note\nRun:")
        #expect(later[1].string.contains("[!TIP]") && !later[1].string.contains("Note"))
    }

    @Test func listsAndQuotesInsideKeepTheirShape() throws {
        let text = try #require(try rendered("> [!CAUTION]\n> - one\n> - two").first)
        // A list straight after the marker leaves the marker a paragraph to itself.
        #expect(text.string == "Caution\n•\tone\n•\ttwo")
        let nested = try #require(try rendered("> [!NOTE]\n> outer\n>\n> > inner").first)
        #expect(attribute(.foregroundColor, of: "inner", in: nested) as? NSColor == theme.secondaryForeground)
    }

    @Test func inlineCodeInsideKeepsItsInk() throws {
        let text = try #require(try rendered("> [!NOTE]\n> Edit `a.toml`.\n>\n> > not `b.toml`").first)
        #expect(attribute(.foregroundColor, of: "a.toml", in: text) as? NSColor == theme.inlineCodeForeground)
        #expect(attribute(.foregroundColor, of: "b.toml", in: text) as? NSColor == theme.secondaryForeground)
        let quote = try #require(try rendered("> Edit `a.toml`.").first)
        #expect(attribute(.foregroundColor, of: "a.toml", in: quote) as? NSColor == theme.secondaryForeground)
    }

    @Test func copyLeavesTheMarkerOut() {
        let snippets = TranscriptMarkdown.copyableSnippets(
            from: "> [!NOTE]\n>\n> Restart\n> it.\n\n> [!NOTE] inline\n\n>     [!NOTE]\n>     code").snippets
        #expect(snippets.first?.text == "Restart it.")
        #expect(snippets.dropFirst().allSatisfy { $0.text.contains("[!NOTE]") })
    }

    @Test func aStreamedCalloutNeverShowsItsMarker() throws {
        for end in ["> [", "> [!WARN", "> [!WARNING]", "> [!WARNING]\n> Back"] {
            #expect(MarkdownDraft.stablePrefix(of: end) == nil)
        }
    }
}
