import Foundation
import Testing
@testable import Ghostty

struct PCodeThemeTests {
    private let user = PCodeTheme.Pair(light: "Gruvbox Light", dark: "Everforest Dark Hard")

    private func overrideText(_ choice: PCodeTheme.Pair, user: PCodeTheme.Pair) -> String {
        PCodeTypography.ghosttyOverrideConfigText(
            codeFamily: nil, codeFamilyAvailable: true,
            theme: choice, userConfig: .init(theme: user), noThemePath: "/state/ghostty-theme-none")
    }

    @Test func overrideOmitsThemeWhenNeitherPickerIsSet() {
        let text = overrideText(PCodeTheme.Pair(), user: user)
        #expect(!text.contains("\ntheme ="))
        #expect(text.contains("window-theme = dark\n"))
        #expect(text.contains("font-family = \"JetBrains Mono\""))
    }

    @Test func defaultIsDarkUnlessGhosttySpecifiesAnAppearanceOrFixedPalette() {
        let empty = PCodeTheme.Pair()
        #expect(overrideText(empty, user: empty).contains("window-theme = dark\n"))
        #expect(overrideText(user, user: empty).contains("window-theme = dark\n"))
        for setting in ["window-theme = system", "window-theme = light", "window-theme = auto",
                        "theme = Xcode Light", "background = #ffffff"] {
            let config = PCodeTheme.userConfig(paths: ["/config"]) {
                $0 == "/config" ? "config-file = extra" : setting
            }
            #expect(config.windowOverride(choice: empty, appearance: nil) == nil)
        }
        let argument = PCodeTheme.userConfig(paths: [], arguments: ["--window-theme=light"])
        #expect(argument.windowOverride(choice: user, appearance: nil) == nil)
    }

    @Test func explicitAppearanceWinsWithoutReplacingThemes() {
        for appearance in [PCodeTheme.WindowAppearance.system, .light, .dark] {
            let text = PCodeTypography.ghosttyOverrideConfigText(
                codeFamily: nil, codeFamilyAvailable: true,
                theme: .init(dark: "Nord"), appearance: appearance,
                userConfig: .init(theme: user, windowTheme: "light"))
            #expect(text.contains("window-theme = \(appearance.rawValue)\n"))
            #expect(text.contains("theme = light:\"Gruvbox Light\",dark:\"Nord\"\n"))
        }
    }

    @Test func overrideFillsADefaultedSideFromTheUserConfig() {
        let lightOnly = overrideText(PCodeTheme.Pair(light: "GitHub Light Default"), user: user)
        #expect(lightOnly.contains(
            "theme = light:\"GitHub Light Default\",dark:\"Everforest Dark Hard\"\n"))

        let darkOnly = overrideText(PCodeTheme.Pair(dark: "Nord"), user: user)
        #expect(darkOnly.contains("theme = light:\"Gruvbox Light\",dark:\"Nord\"\n"))
    }

    @Test func overrideWritesBothChoices() {
        let both = overrideText(PCodeTheme.Pair(light: "Xcode Light", dark: "Xcode Dark"), user: user)
        #expect(both.contains("theme = light:\"Xcode Light\",dark:\"Xcode Dark\"\n"))
    }

    @Test func defaultedSideWithoutAUserThemeUsesTheEmptyThemeFile() {
        let text = overrideText(PCodeTheme.Pair(dark: "Nord"), user: PCodeTheme.Pair())
        #expect(text.contains("theme = light:\"/state/ghostty-theme-none\",dark:\"Nord\"\n"))
    }

    @Test func quotesAndEscapesThemeNames() {
        #expect(PCodeTheme.quoted("A, \"B\"\\C\n") == "\"A, \\\"B\\\"\\\\C\"")
    }

    @Test func parsesUserThemeValues() {
        #expect(PCodeTheme.parseThemeValue("light:Gruvbox Light,dark:Everforest Dark Hard") == user)
        #expect(PCodeTheme.parseThemeValue("dark:Nord, light:\"Xcode, Light\"")
            == PCodeTheme.Pair(light: "Xcode, Light", dark: "Nord"))
        #expect(PCodeTheme.parseThemeValue("\"light:A B,dark:C\"")
            == PCodeTheme.Pair(light: "A B", dark: "C"))
        #expect(PCodeTheme.parseThemeValue("Nord") == PCodeTheme.Pair(light: "Nord", dark: "Nord"))
        #expect(PCodeTheme.parseThemeValue("light:Nord") == nil)
        #expect(PCodeTheme.parseThemeValue("") == nil)
    }

    @Test func userThemeFollowsLoadOrderAndIncludes() {
        let files = [
            "/cfg/ghostty/config": "theme = Nord\nconfig-file = ?extra\nfont-size = 12\n",
            "/cfg/ghostty/config.ghostty": "# theme = Ignored\n",
            "/cfg/ghostty/extra": "theme = light:Gruvbox Light,dark:Everforest Dark Hard\n",
        ]
        let pair = PCodeTheme.userConfig(
            paths: ["/cfg/ghostty/config", "/cfg/ghostty/config.ghostty"],
            read: { files[$0] })
        #expect(pair.theme == user)

        let resetFiles = ["/a": "theme = Nord\n", "/b": "theme =\n"]
        let reset = PCodeTheme.userConfig(paths: ["/a", "/b"], read: { resetFiles[$0] })
        #expect(reset.theme == PCodeTheme.Pair())
    }

    @Test func classifiesThemesByBackgroundLuminance() {
        #expect(PCodeTheme.appearance(ofThemeText: "palette = 0=#000000\nbackground = #fbf1c7\n") == .light)
        #expect(PCodeTheme.appearance(ofThemeText: "background = #1e2326\nforeground = #d3c6aa\n") == .dark)
        #expect(PCodeTheme.appearance(ofThemeText: "background = fff") == .light)
        #expect(PCodeTheme.appearance(ofThemeText: "foreground = #ffffff") == nil)
        #expect(PCodeTheme.appearance(ofThemeText: "selection-background = #ffffff\nbackground = #000000") == .dark)
    }

    @Test func picksFeaturedThemesFirstAndDedupesCaseVariants() {
        let themes: [String: PCodeTheme.Appearance?] = [
            "Nord": .dark,
            "TokyoNight Night": .dark,
            "Tokyonight Night": .dark,
            "Everforest Dark Hard": .dark,
            "Ayu": .dark,
            "zenburn": .dark,
            "Gruvbox Light": .light,
            "Odd": nil,
        ]
        let dark = PCodeTheme.pickerOptions(for: .dark, themes: themes)
        #expect(dark.featured == ["Everforest Dark Hard", "TokyoNight Night", "Nord"])
        #expect(dark.others == ["Ayu", "Odd", "zenburn"])

        let light = PCodeTheme.pickerOptions(for: .light, themes: themes)
        #expect(light.featured == ["Gruvbox Light"])
        #expect(light.others == ["Odd"])
    }
}
