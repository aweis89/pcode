import Foundation
import Testing
@testable import Pcode

struct ThemeTests {
    private let user = AppTheme.Pair(light: "Gruvbox Light", dark: "Everforest Dark Hard")

    private func overrideText(_ choice: AppTheme.Pair, user: AppTheme.Pair) -> String {
        Typography.ghosttyOverrideConfigText(
            codeFamily: nil, codeFamilyAvailable: true,
            theme: choice, userConfig: .init(theme: user), noThemePath: "/state/ghostty-theme-none")
    }

    @Test func overrideOmitsThemeWhenNeitherPickerIsSet() {
        let text = overrideText(AppTheme.Pair(), user: user)
        #expect(!text.contains("\ntheme ="))
        #expect(text.contains("window-theme = dark\n"))
        #expect(text.contains("font-family = \"JetBrains Mono\""))
    }

    @Test func defaultIsDarkUnlessGhosttySpecifiesAnAppearanceOrFixedPalette() {
        let empty = AppTheme.Pair()
        #expect(overrideText(empty, user: empty).contains("window-theme = dark\n"))
        #expect(overrideText(user, user: empty).contains("window-theme = dark\n"))
        for setting in ["window-theme = system", "window-theme = light", "window-theme = auto",
                        "theme = Xcode Light", "background = #ffffff"] {
            let config = AppTheme.userConfig(paths: ["/config"]) {
                $0 == "/config" ? "config-file = extra" : setting
            }
            #expect(config.windowOverride(choice: empty, appearance: nil) == nil)
        }
        let argument = AppTheme.userConfig(paths: [], arguments: ["--window-theme=light"])
        #expect(argument.windowOverride(choice: user, appearance: nil) == nil)
    }

    @Test func explicitAppearanceWinsWithoutReplacingThemes() {
        for appearance in [AppTheme.WindowAppearance.system, .light, .dark] {
            let text = Typography.ghosttyOverrideConfigText(
                codeFamily: nil, codeFamilyAvailable: true,
                theme: .init(dark: "Nord"), appearance: appearance,
                userConfig: .init(theme: user, windowTheme: "light"))
            #expect(text.contains("window-theme = \(appearance.rawValue)\n"))
            #expect(text.contains("theme = light:\"Gruvbox Light\",dark:\"Nord\"\n"))
        }
    }

    @Test func overrideFillsADefaultedSideFromTheUserConfig() {
        let lightOnly = overrideText(AppTheme.Pair(light: "GitHub Light Default"), user: user)
        #expect(lightOnly.contains(
            "theme = light:\"GitHub Light Default\",dark:\"Everforest Dark Hard\"\n"))

        let darkOnly = overrideText(AppTheme.Pair(dark: "Nord"), user: user)
        #expect(darkOnly.contains("theme = light:\"Gruvbox Light\",dark:\"Nord\"\n"))
    }

    @Test func overrideWritesBothChoices() {
        let both = overrideText(AppTheme.Pair(light: "Xcode Light", dark: "Xcode Dark"), user: user)
        #expect(both.contains("theme = light:\"Xcode Light\",dark:\"Xcode Dark\"\n"))
    }

    @Test func defaultedSideWithoutAUserThemeUsesTheEmptyThemeFile() {
        let text = overrideText(AppTheme.Pair(dark: "Nord"), user: AppTheme.Pair())
        #expect(text.contains("theme = light:\"/state/ghostty-theme-none\",dark:\"Nord\"\n"))
    }

    @Test func quotesAndEscapesThemeNames() {
        #expect(AppTheme.quoted("A, \"B\"\\C\n") == "\"A, \\\"B\\\"\\\\C\"")
    }

    @Test func parsesUserThemeValues() {
        #expect(AppTheme.parseThemeValue("light:Gruvbox Light,dark:Everforest Dark Hard") == user)
        #expect(AppTheme.parseThemeValue("dark:Nord, light:\"Xcode, Light\"")
            == AppTheme.Pair(light: "Xcode, Light", dark: "Nord"))
        #expect(AppTheme.parseThemeValue("\"light:A B,dark:C\"")
            == AppTheme.Pair(light: "A B", dark: "C"))
        #expect(AppTheme.parseThemeValue("Nord") == AppTheme.Pair(light: "Nord", dark: "Nord"))
        #expect(AppTheme.parseThemeValue("light:Nord") == nil)
        #expect(AppTheme.parseThemeValue("") == nil)
    }

    @Test func userThemeFollowsLoadOrderAndIncludes() {
        let files = [
            "/cfg/ghostty/config": "theme = Nord\nconfig-file = ?extra\nfont-size = 12\n",
            "/cfg/ghostty/config.ghostty": "# theme = Ignored\n",
            "/cfg/ghostty/extra": "theme = light:Gruvbox Light,dark:Everforest Dark Hard\n",
        ]
        let pair = AppTheme.userConfig(
            paths: ["/cfg/ghostty/config", "/cfg/ghostty/config.ghostty"],
            read: { files[$0] })
        #expect(pair.theme == user)

        let resetFiles = ["/a": "theme = Nord\n", "/b": "theme =\n"]
        let reset = AppTheme.userConfig(paths: ["/a", "/b"], read: { resetFiles[$0] })
        #expect(reset.theme == AppTheme.Pair())
    }

    @Test func classifiesThemesByBackgroundLuminance() {
        #expect(AppTheme.appearance(ofThemeText: "palette = 0=#000000\nbackground = #fbf1c7\n") == .light)
        #expect(AppTheme.appearance(ofThemeText: "background = #1e2326\nforeground = #d3c6aa\n") == .dark)
        #expect(AppTheme.appearance(ofThemeText: "background = fff") == .light)
        #expect(AppTheme.appearance(ofThemeText: "foreground = #ffffff") == nil)
        #expect(AppTheme.appearance(ofThemeText: "selection-background = #ffffff\nbackground = #000000") == .dark)
    }

    @Test func picksFeaturedThemesFirstAndDedupesCaseVariants() {
        let themes: [String: AppTheme.Appearance?] = [
            "Nord": .dark,
            "TokyoNight Night": .dark,
            "Tokyonight Night": .dark,
            "Everforest Dark Hard": .dark,
            "Ayu": .dark,
            "zenburn": .dark,
            "Gruvbox Light": .light,
            "Odd": nil,
        ]
        let dark = AppTheme.pickerOptions(for: .dark, themes: themes)
        #expect(dark.featured == ["Everforest Dark Hard", "TokyoNight Night", "Nord"])
        #expect(dark.others == ["Ayu", "Odd", "zenburn"])

        let light = AppTheme.pickerOptions(for: .light, themes: themes)
        #expect(light.featured == ["Gruvbox Light"])
        #expect(light.others == ["Odd"])
    }
}
