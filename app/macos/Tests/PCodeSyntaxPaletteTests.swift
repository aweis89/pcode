import AppKit
import Foundation
import Testing
@testable import Ghostty

struct PCodeSyntaxPaletteTests {
    private static func rgb(_ hex: String) -> NSColor {
        PCodeRGB(hex: hex)!.nsColor
    }

    /// (code background, foreground) pairs across the range of terminal themes.
    private static let themes: [(name: String, background: NSColor, foreground: NSColor)] = [
        ("very dark", rgb("#0b0b0e"), rgb("#e6e6e6")),
        ("mid-grey dark", rgb("#4a4a4a"), rgb("#f0f0f0")),
        ("warm dark", rgb("#2b2118"), rgb("#ebdbb2")),
        ("warm sepia light", rgb("#f1e7d0"), rgb("#433422")),
        ("pure white", rgb("#ffffff"), rgb("#1a1a1a")),
        // A transcript theme's own code background, as code blocks draw it.
        ("transcript dark", PCodeTranscriptTheme.make(background: rgb("#282c34"), foreground: rgb("#abb2bf")).codeBackground, rgb("#abb2bf")),
    ]

    private static let tokenKinds: [PCodeSyntaxToken.Kind] = [
        .keyword, .string, .number, .type, .function, .property, .operator, .punctuation,
        .tag, .attribute, .builtin, .boolean, .constant, .regex, .inserted, .deleted,
    ]

    private static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        PCodeRGB(nsColor: a)!.contrast(with: PCodeRGB(nsColor: b)!)
    }

    @Test func tokenColorsMeetContrastFloorOnEveryBackground() {
        for theme in Self.themes {
            let palette = PCodeSyntaxPalette.make(background: theme.background, foreground: theme.foreground)
            for kind in Self.tokenKinds {
                let ratio = Self.contrast(palette.color(for: kind), theme.background)
                #expect(ratio >= PCodeSyntaxPalette.minimumContrast - 0.01, "\(theme.name) \(kind): \(ratio)")
            }
            let comment = Self.contrast(palette.comment, theme.background)
            #expect(comment >= PCodeSyntaxPalette.commentMinimumContrast - 0.01, "\(theme.name) comment: \(comment)")
        }
    }

    @Test func plainTextKeepsTheThemeForeground() {
        let fg = Self.rgb("#ebdbb2")
        let palette = PCodeSyntaxPalette.make(background: Self.rgb("#2b2118"), foreground: fg)
        #expect(palette.plain == fg)
        #expect(palette.variable == fg)
        #expect(palette.isDark)
        #expect(!PCodeSyntaxPalette.make(background: Self.rgb("#f1e7d0"), foreground: Self.rgb("#433422")).isDark)
    }

    @Test func tokensKeepTheirHueIdentity() {
        // Keywords stay red-dominant, strings green-dominant, functions blue-dominant.
        for theme in Self.themes {
            let palette = PCodeSyntaxPalette.make(background: theme.background, foreground: theme.foreground)
            let keyword = PCodeRGB(nsColor: palette.keyword)!
            let string = PCodeRGB(nsColor: palette.string)!
            let function = PCodeRGB(nsColor: palette.function)!
            #expect(keyword.red > keyword.green && keyword.red > keyword.blue, "\(theme.name) keyword")
            #expect(string.green > string.red && string.green > string.blue, "\(theme.name) string")
            #expect(function.blue > function.red && function.blue > function.green, "\(theme.name) function")
        }
    }

    @Test func paletteFollowsTheBackground() {
        let fg = Self.rgb("#e6e6e6")
        let a = PCodeSyntaxPalette.make(background: Self.rgb("#0b0b0e"), foreground: fg)
        let b = PCodeSyntaxPalette.make(background: Self.rgb("#4a4a4a"), foreground: fg)
        #expect(a != b)
        #expect(a == PCodeSyntaxPalette.make(background: Self.rgb("#0b0b0e"), foreground: fg))
    }

    // MARK: - Fonts

    private static func codeFonts() -> [NSFont] {
        var fonts = [
            NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
        ]
        if let jetBrains = NSFont(name: "JetBrainsMono-Regular", size: 13) { fonts.append(jetBrains) }
        return fonts
    }

    private static func highlighted(font: NSFont) -> NSAttributedString {
        let tokens = [
            PCodeSyntaxToken(content: "// note", kind: .comment),
            PCodeSyntaxToken(content: "\n", kind: .plain),
            PCodeSyntaxToken(content: "let", kind: .keyword),
            PCodeSyntaxToken(content: " x = ", kind: .plain),
            PCodeSyntaxToken(content: "1", kind: .number),
        ]
        let palette = PCodeSyntaxPalette.make(background: .black, foreground: .white)
        return PCodePrismSyntaxHighlighter.attributedString(from: tokens, font: font, palette: palette, lineHeight: 18)
    }

    private static func font(in text: NSAttributedString, at index: Int) -> NSFont {
        text.attribute(.font, at: index, effectiveRange: nil) as! NSFont
    }

    @Test func commentsAreItalic() {
        for base in Self.codeFonts() {
            let text = Self.highlighted(font: base)
            #expect(PCodeSyntaxFonts.isItalic(Self.font(in: text, at: 0)), "\(base.fontName)")
            #expect(!PCodeSyntaxFonts.isItalic(Self.font(in: text, at: 10)), "\(base.fontName)")
        }
    }

    @Test func keywordsAreOneStepHeavier() {
        for base in Self.codeFonts() {
            let text = Self.highlighted(font: base)
            let keyword = Self.font(in: text, at: 8)
            let plain = Self.font(in: text, at: 12)
            #expect(plain == base)
            #expect(NSFontManager.shared.weight(of: keyword) > NSFontManager.shared.weight(of: base), "\(base.fontName) -> \(keyword.fontName)")
        }
    }

    @Test func styledTokensDoNotChangeLineWidths() {
        for base in Self.codeFonts() {
            let code = "// note\nlet x = 1"
            let plain = PCodePrismSyntaxHighlighter.plainAttributedString(
                code: code, font: base, foreground: .white, lineHeight: 18)
            let styled = Self.highlighted(font: base)
            for (plainLine, styledLine) in zip(Self.lines(plain), Self.lines(styled)) {
                #expect(abs(plainLine.size().width - styledLine.size().width) < 0.01, "\(base.fontName)")
            }
        }
    }

    private static func lines(_ text: NSAttributedString) -> [NSAttributedString] {
        let ns = text.string as NSString
        var out: [NSAttributedString] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byLines) { _, range, _, _ in
            out.append(text.attributedSubstring(from: range))
        }
        return out
    }
}
