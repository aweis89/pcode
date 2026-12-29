import AppKit
import Testing
@testable import Pcode

@MainActor
struct AppCanvasTests {
    nonisolated static let canvases = AppPalette.all.flatMap { palette in
        AppCanvas.Tone.allCases.map { AppCanvas(palette: palette, tone: $0) }
    }

    @Test(arguments: canvases) func everythingReadsOnItsCanvas(canvas: AppCanvas) {
        let background = canvas.background
        #expect(canvas.foreground.contrast(with: background) >= 12)
        for role in AppPalette.Role.allCases where role != .runningTrail {
            let pair = canvas.palette.pair(role)
            let color = ThemeRGB(hex: canvas.tone.isLight ? pair.light : pair.dark)
            #expect(color.contrast(with: background) >= 4.5, "\(canvas.fileName) \(role)")
        }
        // Black and white (0, 7, 8, 15) are canvas greys by nature; the hues have to read.
        for index in Array(1...6) + Array(9...14) {
            #expect(canvas.ansi[index].contrast(with: background) >= 4.4, "\(canvas.fileName) ansi \(index)")
        }
    }

    @Test(arguments: canvases) func agentProseStaysComfortable(canvas: AppCanvas) throws {
        for style in ProseColor.allCases {
            let prose = try #require(ThemeRGB(nsColor: style.color(
                foreground: canvas.foreground.nsColor, background: canvas.background.nsColor,
                accent: canvas.palette.color(.accent))))
            #expect(prose.contrast(with: canvas.background) >= 6.95, "\(canvas.fileName) \(style)")
        }
    }

    /// Peek's drawer always rises off the session, and its status marks still read there.
    @Test(arguments: canvases) func frameAndPeekDrawerSuitTheCanvas(canvas: AppCanvas) throws {
        let recessed = canvas.tone.recessesFrame
        let base = canvas.background.nsColor
        let frame = try #require(ThemeRGB(nsColor: ChromeStyle.frameNSColor(for: base, recessed: recessed)))
        let drawer = try #require(ThemeRGB(nsColor: ChromeStyle.peekDrawerNSColor(for: base, recessedFrame: recessed)))
        let session = canvas.background.luminance
        if canvas.tone.isLight || recessed {
            #expect(frame.luminance < session)
        } else {
            #expect(frame.luminance > session)
        }
        if canvas.tone.isLight {
            #expect(drawer == frame)
        } else {
            #expect(drawer.luminance > session)
        }
        #expect(canvas.foreground.contrast(with: drawer) >= 10)
        for role in AppPalette.Role.allCases where role != .runningTrail {
            let pair = canvas.palette.pair(role)
            let color = ThemeRGB(hex: canvas.tone.isLight ? pair.light : pair.dark)
            #expect(color.contrast(with: drawer) >= 4.2, "\(canvas.fileName) \(role) in Peek")
        }
    }

    /// Soft Dark is Dark inside out: its session is about Dark's sidebar, and the reverse.
    /// "Match model" draws a session's palette on whatever canvas was picked.
    @Test func modelPalettesReadOnEveryCanvas() {
        for palette in [AppPalette.ember, .jade, .cobalt, .graphite] {
            for canvas in Self.canvases {
                for role in AppPalette.Role.allCases where role != .runningTrail {
                    let pair = palette.pair(role)
                    let color = ThemeRGB(hex: canvas.tone.isLight ? pair.light : pair.dark)
                    #expect(color.contrast(with: canvas.background) >= 4.5, "\(palette.id) \(role) on \(canvas.fileName)")
                }
            }
        }
    }

    @Test func softDarkInvertsDark() throws {
        for palette in AppPalette.all {
            let soft = AppCanvas(palette: palette, tone: .softDark).background
            let dark = AppCanvas(palette: palette, tone: .dark).background
            let softFrame = try #require(ThemeRGB(nsColor: ChromeStyle.frameNSColor(for: soft.nsColor, recessed: true)))
            let darkFrame = try #require(ThemeRGB(nsColor: ChromeStyle.frameNSColor(for: dark.nsColor)))
            #expect(abs(OKLab(soft).l - OKLab(darkFrame).l) < 0.035, "\(palette.id)")
            #expect(abs(OKLab(softFrame).l - OKLab(dark).l) < 0.035, "\(palette.id)")
        }
    }

    /// A `background` in the user's Ghostty config wins over the canvas, whatever the tone.
    @Test func frameStaysVisibleAroundABlackSession() throws {
        let black = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let frame = try #require(ThemeRGB(nsColor: ChromeStyle.frameNSColor(for: black, recessed: true)))
        #expect(frame.luminance > 0)
    }

    @Test func proseKeepsALowContrastThemeReadable() throws {
        let (background, foreground) = (NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        let prose = try #require(ThemeRGB(nsColor: ProseColor.tinted.color(
            foreground: foreground, background: background, accent: AppPalette.forest.color(.accent))))
        let given = try #require(ThemeRGB(nsColor: foreground)).contrast(with: ThemeRGB(red: 1, green: 1, blue: 1))
        #expect(prose.contrast(with: ThemeRGB(red: 1, green: 1, blue: 1)) >= given - 0.05)
    }

    @Test func tonesClassifyAndNamesAreUnique() {
        #expect(Set(Self.canvases.map(\.fileName)).count == Self.canvases.count)
        for canvas in Self.canvases {
            #expect((canvas.background.luminance >= 0.18) == canvas.tone.isLight)
            #expect(canvas.ghosttyTheme.contains("\nbackground = \(canvas.background.hexString)\n"))
            #expect(canvas.ghosttyTheme.split(separator: "\n").count == 22)
        }
        for palette in AppPalette.all {
            let dark = AppCanvas(palette: palette, tone: .dark).background.luminance
            #expect(AppCanvas(palette: palette, tone: .hardDark).background.luminance < dark / 2)
        }
    }

    @Test func derivedThemesKeepTheirOwnProse() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        #expect(theme.prose != theme.foreground)
        let muted = ThinkingCardView.mutedTheme(theme)
        #expect(muted.prose == muted.foreground)
    }

    @Test func terminalUsesNativeCanvasesEvenWithLegacyThemePreferences() throws {
        let scratch = ScratchDefaults("canvas")
        scratch.defaults.set(true, forKey: "PcodeUsesGhosttyThemes")
        scratch.defaults.set("Nord Light", forKey: "PCodeThemeLight")
        defer { scratch.remove() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("override.conf").path
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        typography.lightPalette = .forest
        typography.darkPalette = .midnight
        typography.canvasMode = .hardDark
        #expect(typography.canvasMode == .hardDark)

        let written = try #require(typography.syncGhosttyOverrideFile(to: path, userConfig: .init()))
        let text = try String(contentsOfFile: written, encoding: .utf8)
        #expect(text.contains("window-theme = dark\n"))
        #expect(text.contains("light:\"\(dir.path)/pcode-theme-forest-light\",dark:\"\(dir.path)/pcode-theme-midnight-hard-dark\""))
        #expect(try String(contentsOf: dir.appendingPathComponent("pcode-theme-forest-light"), encoding: .utf8)
            == AppCanvas(palette: .forest, tone: .light).ghosttyTheme)

        #expect(try String(contentsOf: dir.appendingPathComponent("pcode-theme-midnight-hard-dark"), encoding: .utf8)
            == AppCanvas(palette: .midnight, tone: .hardDark).ghosttyTheme)
        typography.reset()
        #expect(typography.darkCanvas == .dark && typography.proseColor == .soft)
    }

    @Test func blockedThemeFileKeepsTerminalOverridesAndFollowsSystem() throws {
        let scratch = ScratchDefaults("canvas-inline")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let light = AppCanvas(palette: typography.lightPalette, tone: .light)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(light.fileName), withIntermediateDirectories: true)
        let path = try #require(typography.syncGhosttyOverrideFile(
            to: dir.appendingPathComponent("override.conf").path, userConfig: .init(), systemIsDark: true))
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("drag-handle = never\n"))
        #expect(text.contains(AppCanvas(palette: typography.darkPalette, tone: .dark).ghosttyTheme))
        #expect(typography.overrideIsStale(systemIsDark: false))
    }

    @Test func followsMacOSWhateverTheGhosttyConfigSays() throws {
        let scratch = ScratchDefaults("canvas-system")
        defer { scratch.remove() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("override.conf").path
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        #expect(typography.canvasMode == .system)

        func override(_ config: String, systemIsDark: Bool) throws -> String {
            let user = AppTheme.userConfig(paths: ["/config"]) { _ in config }
            let written = typography.syncGhosttyOverrideFile(to: path, userConfig: user, systemIsDark: systemIsDark)
            return try String(contentsOfFile: #require(written), encoding: .utf8)
        }
        let light = AppCanvas(palette: .ember, tone: .light).ghosttyTheme + "bold-color =\n"
        let dark = AppCanvas(palette: .violet, tone: .dark).ghosttyTheme + "bold-color =\n"

        var text = try override("window-theme = light\n", systemIsDark: true)
        #expect(text.contains("window-theme = system\n"))
        #expect(typography.overrideSystemIsDark == nil)
        #expect(!text.contains("background ="))

        // A colour in the user's config wins over any theme, so Pcode's have to come after it.
        text = try override("background = #fdf6e3\n", systemIsDark: true)
        #expect(text.hasSuffix(dark))
        // Reloading makes AppKit report the same side again: only a switch is stale.
        #expect(!typography.overrideIsStale(systemIsDark: true))
        #expect(typography.overrideIsStale(systemIsDark: false))
        text = try override("palette = 0=#fdf6e3\n", systemIsDark: false)
        #expect(text.hasSuffix(light))

        typography.canvasMode = .dark
        text = try override("background = #fdf6e3\n", systemIsDark: false)
        #expect(text.hasSuffix(dark))
        #expect(!typography.overrideIsStale(systemIsDark: false))
    }

    @Test func openResultsRedrawWhenTheirColorsChange() {
        let saved = (AppPalette.current, AppPalette.currentProse)
        defer {
            AppPalette.use(saved.0)
            AppPalette.currentProse = saved.1
        }
        func card() -> ResultMarkdown {
            ResultMarkdown(
                markdown: "Hi", typography: Typography.shared.snapshot, background: .black, foreground: .white,
                isDark: true, directory: "/", openFile: { _, _, _ in }, palette: .current)
        }
        AppPalette.currentProse = .soft
        let before = card()
        #expect(before == card())
        AppPalette.currentProse = .tinted
        #expect(before != card())
    }

    @Test func modeAndProsePersist() {
        let scratch = ScratchDefaults("canvas-persist")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        typography.canvasMode = .hardDark
        typography.canvasMode = .system
        typography.proseColor = .tinted
        let restored = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        #expect(restored.canvasMode == .system)
        #expect(restored.darkCanvas == .hardDark, "System keeps the dark canvas picked last")
        #expect(restored.proseColor == .tinted)
        restored.canvasMode = .softDark
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).canvasMode == .softDark)
    }

    @Test func hardDarkSurvivesTheOldSetting() {
        let scratch = ScratchDefaults("canvas-legacy")
        defer { scratch.remove() }
        scratch.defaults.set(true, forKey: "PcodeHardDark")
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).darkCanvas == .hardDark)
        scratch.defaults.set("light", forKey: "PcodeDarkCanvas")
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).darkCanvas == .hardDark)
    }

    @Test func togglingSystemLightSystemReturnsToDefaultAppearance() {
        let scratch = ScratchDefaults("canvas-system-reset")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        #expect(AppearanceSettingsPane.isAtDefaults(typography))

        typography.canvasMode = .light
        #expect(typography.windowAppearance == .light)
        #expect(!AppearanceSettingsPane.isAtDefaults(typography))

        typography.canvasMode = .system
        #expect(typography.windowAppearance == nil)
        #expect(AppearanceSettingsPane.isAtDefaults(typography))

        // Legacy saved `.system` is also treated as default so Reset stays disabled.
        typography.windowAppearance = .system
        #expect(AppearanceSettingsPane.isAtDefaults(typography))
    }
}
