import AppKit
import SwiftUI
import Testing
@testable import Pcode

@MainActor
struct AppPaletteTests {
    private func rgb(_ color: NSColor, dark: Bool) throws -> NSColor {
        var resolved: NSColor?
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        return try #require(resolved)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ color: NSColor) -> Double {
            func linear(_ v: CGFloat) -> Double {
                v <= 0.04045 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        let (low, high) = (min(luminance(a), luminance(b)), max(luminance(a), luminance(b)))
        return (high + 0.05) / (low + 0.05)
    }

    @Test(arguments: AppPalette.all) func everyRoleReadsOnBothCanvases(palette: AppPalette) throws {
        let darkCanvas = NSColor(srgbRed: 0.157, green: 0.173, blue: 0.204, alpha: 1)
        let ink = NSColor(srgbRed: 0x19 / 255, green: 0x17 / 255, blue: 0x2B / 255, alpha: 1)
        for role in AppPalette.Role.allCases where role != .runningTrail {
            #expect(contrast(try rgb(palette.color(role), dark: true), darkCanvas) >= 4.5, "\(role) dark")
            #expect(contrast(try rgb(palette.color(role), dark: false), .init(srgbRed: 1, green: 1, blue: 1, alpha: 1)) >= 4.5, "\(role) light")
        }
        #expect(AppPalette.inkOnAccent == 0x19172B)
        #expect(contrast(try rgb(palette.color(.accent), dark: true), ink) >= 4.5, "icons on a filled button")
    }

    /// Running, waiting, done and failed must not share a colour in any palette.
    @Test func statusColorsStayApartAndIDsAreUnique() {
        #expect(Set(AppPalette.all.map(\.id)).count == AppPalette.all.count)
        for palette in AppPalette.all {
            let status = [AppPalette.Role.running, .attention, .success, .error].map { palette.pair($0) }
            #expect(Set(status.map(\.dark)).count == 4, "\(palette.id)")
            #expect(Set(status.map(\.light)).count == 4, "\(palette.id)")
            // Not only unequal: far enough apart to tell at a glance.
            for (i, a) in status.enumerated() {
                for b in status[(i + 1)...] {
                    for (x, y) in [(a.dark, b.dark), (a.light, b.light)] {
                        let (p, q) = (OKLab(ThemeRGB(hex: x)), OKLab(ThemeRGB(hex: y)))
                        let distance = hypot(hypot(p.l - q.l, p.a - q.a), p.b - q.b)
                        #expect(distance > 0.08, "\(palette.id) \(a) \(b)")
                    }
                }
            }
        }
    }

    /// `NSColor` equality is how a cached transcript theme notices a switch.
    @Test func themesOfTwoPalettesAreUnequal() {
        let base = TranscriptTheme.make(background: .black, foreground: .white)
        #expect(base.withAccent(AppPalette.violet.color(.accent)) == base.withAccent(AppPalette.violet.color(.accent)))
        // Violet and Aurora share an accent value; the palette still differs.
        #expect(base.withAccent(AppPalette.violet.color(.accent)) != base.withAccent(AppPalette.aurora.color(.accent)))
    }

    /// The asset colours controls AppKit draws itself, so it has to match the default palette.
    @Test func defaultAccentMatchesTheAssetCatalog() throws {
        struct Catalog: Decodable {
            struct Entry: Decodable {
                struct Value: Decodable { let components: [String: String] }
                let color: Value
                let appearances: [[String: String]]?
            }
            let colors: [Entry]
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../App/Assets.xcassets/AccentColor.colorset/Contents.json")
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: file))
        #expect(catalog.colors.count == 2)
        for entry in catalog.colors {
            let accent = try rgb(AppPalette.standard.color(.accent), dark: entry.appearances != nil)
            for (name, value) in [
                ("red", accent.redComponent), ("green", accent.greenComponent), ("blue", accent.blueComponent),
            ] {
                let asset = try #require(entry.color.components[name].flatMap(Double.init))
                #expect(abs(asset - Double(value)) < 0.01, "\(name)")
            }
        }
    }

    @Test(arguments: [
        ("claude:claude-opus-5-6", AppPalette.ember),
        ("claude@work:opus", .ember),
        ("grok:claude-sonnet-5-6", .ember),
        ("openrouter:anthropic/claude-opus-5.6", .ember),
        ("bedrock:us.anthropic.claude-opus-5-6", .ember),
        ("openai-codex:gpt-6.2-sol", .jade),
        ("openai:o3", .jade),
        ("antigravity:gemini-4-neon", .cobalt),
        ("grok:grok-4.7", .graphite),
        ("openrouter:x-ai/grok-4.7", .graphite),
    ]) func modelsMatchTheirMakersPaletteThroughAnyProvider(model: String, palette: AppPalette) {
        #expect(AppPalette.matching(model: model) == palette)
    }

    /// A gateway's name says nothing about whose model it serves.
    @Test(arguments: ["grok:composer-2.5", "antigravity:mystery", "openai-chat:deepseek-v4", "ollama:qwen3-claude-distill", "auto", ""])
    func otherModelsKeepThePickedPalette(model: String) {
        #expect(AppPalette.matching(model: model) == nil)
    }

    @Test func matchModelIsOffUntilChosenAndLeavesTheCanvasAlone() {
        let scratch = ScratchDefaults("palette-match")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        typography.lightPalette = .rose
        typography.darkPalette = .rose
        #expect(typography.palette(forModel: "claude:opus") == .rose)
        typography.matchesModel = true
        #expect(typography.palette(forModel: "claude:opus") == .ember)
        #expect(typography.palette(forModel: "ollama:qwen3") == .rose)
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).matchesModel)
        typography.reset()
        #expect(!Typography(defaults: scratch.defaults, codeFamilyAvailable: true).matchesModel)
    }

    /// Two sessions side by side: each root's views, and the drawing code fed by them, take
    /// their own palette rather than the app's.
    @Test(arguments: [true, false]) func roleColorsFollowTheSessionTheyAreDrawnIn(dark: Bool) throws {
        for palette in [AppPalette.ember, .cobalt] {
            for (color, role) in [
                (Color.pcodeRunning, AppPalette.Role.running), (.pcodeAttention, .attention), (.pcodeError, .error),
            ] {
                let drawn = ThemeRGB(nsColor: color.resolved(isDark: dark, palette: palette))
                let pair = palette.pair(role)
                #expect(drawn?.hexString == ThemeRGB(hex: dark ? pair.dark : pair.light).hexString)
            }
            let theme = TranscriptTheme.make(
                background: dark ? .black : .white, foreground: dark ? .white : .black, palette: palette)
            #expect(theme.accent == palette.color(.accent))
            #expect(ThinkingCardView.thinkingTheme(theme).palette == palette)
            let transcript = TranscriptScrollView(theme: .make(background: .black, foreground: .white))
            transcript.transcriptDocumentView.updateAppearance(
                typography: Typography.shared.snapshot, theme: theme)
            #expect(transcript.transcriptDocumentView.reveals.look.params.tintColor == palette.color(.accent))
        }
    }

    @Test func choicePersistsAndResets() {
        let scratch = ScratchDefaults("palette")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        func restored() -> Typography { Typography(defaults: scratch.defaults, codeFamilyAvailable: true) }
        #expect(typography.palette == .standard)
        typography.darkPalette = .cobalt
        #expect(restored().lightPalette == .ember)
        #expect(restored().darkPalette == .cobalt)
        typography.lightPalette = .forest
        #expect(restored().palette == .paired(light: .forest, dark: .cobalt))
        typography.reset()
        #expect(restored().palette == .standard)
        scratch.defaults.set("no-such-palette", forKey: "PcodeLightPalette")
        #expect(restored().palette == .standard)
    }

    /// One palette for both appearances, from before each had its own.
    @Test func theOldSharedPaletteFillsBothSidesUntilEachIsPicked() {
        let scratch = ScratchDefaults("palette-shared")
        defer { scratch.remove() }
        scratch.defaults.set("rose", forKey: "PcodeColorPalette")
        func restored() -> Typography { Typography(defaults: scratch.defaults, codeFamilyAvailable: true) }
        #expect(restored().palette == .rose)
        restored().darkPalette = .violet
        #expect(restored().palette == .paired(light: .rose, dark: .violet), "a default is a choice too")
        restored().reset()
        #expect(restored().palette == .standard)
    }

    @Test func aPairTakesEachSideFromItsOwnPalette() {
        let pair = AppPalette.paired(light: .midnight, dark: .lagoon)
        for role in AppPalette.Role.allCases {
            #expect(pair.pair(role).light == AppPalette.midnight.pair(role).light)
            #expect(pair.pair(role).dark == AppPalette.lagoon.pair(role).dark)
        }
        #expect(pair != .paired(light: .midnight, dark: .rose))
        #expect(AppPalette.paired(light: .rose, dark: .rose) == .rose)
    }

    @Test func settingsSayWhenEachSideApplies() {
        let scratch = ScratchDefaults("palette-usage")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        #expect(typography.fixedAppearance == nil)
        #expect(typography.usage(of: .dark, current: .dark) == "In use now")
        #expect(typography.usage(of: .light, current: .dark) == "Used when macOS is in light mode")
        typography.canvasMode = .softDark
        #expect(typography.fixedAppearance == .dark)
        #expect(typography.usage(of: .light, current: .dark) == "Not used while Appearance is Soft Dark")
    }

    /// Opposite-appearance palette cards (e.g. a Light card in a Dark window) must resolve
    /// prompt fills, selection accents, and on-accent inks using the card's own appearance.
    @Test func oppositeAppearanceCardsAndPromptFillIgnoreHostDrawingAppearance() throws {
        // Midnight has completely distinct light (navy) vs. dark (gold) accents.
        let palette = AppPalette.midnight
        let lightCanvas = AppCanvas(palette: palette, tone: .light)
        let darkCanvas = AppCanvas(palette: palette, tone: .dark)
        let lightTheme = PaletteCard.previewTheme(for: lightCanvas)
        let darkTheme = PaletteCard.previewTheme(for: darkCanvas)
        #expect(!lightTheme.isDark && darkTheme.isDark)

        let expectedLightAccent = ThemeRGB(hex: palette.pair(.accent).light)
        let expectedDarkAccent = ThemeRGB(hex: palette.pair(.accent).dark)

        // Evaluate a Light theme's promptFill while AppKit's current drawing appearance is Dark.
        var lightFillInDarkWindow: NSColor?
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            lightFillInDarkWindow = lightTheme.promptFill(.rightPill, accent: palette.color(.accent))
        }
        let lightFillRGB = try #require(lightFillInDarkWindow.flatMap { ThemeRGB(nsColor: $0) })
        #expect(lightFillRGB.hexString == expectedLightAccent.hexString)
        #expect(abs((lightFillInDarkWindow?.alphaComponent ?? 0) - 0.08) < 0.001)

        // Evaluate a Dark theme's promptFill while AppKit's current drawing appearance is Light.
        var darkFillInLightWindow: NSColor?
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            darkFillInLightWindow = darkTheme.promptFill(.rightPill, accent: palette.color(.accent))
        }
        let darkFillRGB = try #require(darkFillInLightWindow.flatMap { ThemeRGB(nsColor: $0) })
        #expect(darkFillRGB.hexString == expectedDarkAccent.hexString)
        #expect(abs((darkFillInLightWindow?.alphaComponent ?? 0) - 0.16) < 0.001)

        // PaletteCard's role colors and on-accent foreground follow card `isDark`, not host appearance.
        var cardAccentInOppositeWindow: NSColor?
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            cardAccentInOppositeWindow = PaletteCard.resolvedNSColor(.accent, palette: palette, isDark: false)
        }
        #expect(try #require(cardAccentInOppositeWindow.flatMap { ThemeRGB(nsColor: $0) }).hexString == expectedLightAccent.hexString)
        #expect(try #require(ThemeRGB(nsColor: PaletteCard.onAccentNSColor(isDark: false))).hexString == "#ffffff")
        #expect(try #require(ThemeRGB(nsColor: PaletteCard.onAccentNSColor(isDark: true))).hexString == ThemeRGB(hex: AppPalette.inkOnAccent).hexString)
    }
}
