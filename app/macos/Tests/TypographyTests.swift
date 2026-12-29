import Foundation
import os
import SwiftUI
import Testing
@testable import Pcode

struct TypographyTests {
    private func withFreshDefaults(_ body: (UserDefaults) -> Void) {
        let scratch = ScratchDefaults("typography")
        defer { scratch.remove() }
        body(scratch.defaults)
    }

    @Test func defaultsMatchExpectedValues() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(typo.style == .sansAndMono)
            #expect(typo.size == 16)
            #expect((14...15).contains(typo.snapshot.codeNSFont(scale: typo.snapshot.codeBlockScale).pointSize))
            #expect(Typography.secondarySize == 13)
            #expect(typo.weight == .medium)
            #expect(typo.inlineCodeScale < 1.0)
        }
    }

    @Test func windowAppearancePersistsAndResets() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(typo.windowAppearance == nil)
            for appearance in [AppTheme.WindowAppearance.light, .system, .dark] {
                typo.windowAppearance = appearance
                let restored = Typography(defaults: defaults, codeFamilyAvailable: true)
                #expect(restored.windowAppearance == appearance)
            }
            typo.reset()
            #expect(Typography(defaults: defaults, codeFamilyAvailable: true).windowAppearance == nil)
        }
    }

    @Test func proseDefaultsToAvenirWithExplicitSystemOption() {
        func snapshot(_ family: String?) -> TypographySnapshot {
            TypographySnapshot(
                style: .sansAndMono, size: 15, weight: .regular,
                codeFamilyAvailable: true, proseFamily: family)
        }
        #expect(snapshot(nil).resolvedProseFamily == "Avenir")
        #expect(snapshot(nil).proseNSFont().familyName == "Avenir")
        #expect(snapshot(Typography.systemProseFamily).resolvedProseFamily == nil)
        let system = snapshot(Typography.systemProseFamily).proseNSFont()
        #expect(system.familyName == NSFont.systemFont(ofSize: 15).familyName)
        #expect(snapshot("Georgia").resolvedProseFamily == "Georgia")
    }

    @Test func persistsAndReloadsPreferences() {
        withFreshDefaults { defaults in
            let first = Typography(defaults: defaults, codeFamilyAvailable: true)
            first.style = .mono
            first.size = 17
            first.weight = .bold

            let reloaded = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(reloaded.style == .mono)
            #expect(reloaded.size == 17)
            #expect(reloaded.weight == .bold)
            #expect(reloaded.inlineCodeScale == 1.0)
        }
    }

    @Test func clampsSizeBoundsAndNonFiniteValues() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: false)
            typo.size = 4
            #expect(typo.size == Typography.minSize)
            typo.size = 99
            #expect(typo.size == Typography.maxSize)
            typo.size = .nan
            #expect(typo.size == Typography.defaultSize)
            typo.size = .infinity
            #expect(typo.size == Typography.maxSize)
            typo.size = -.infinity
            #expect(typo.size == Typography.minSize)

            typo.decreaseSize()
            #expect(typo.size == Typography.minSize)
            typo.increaseSize()
            #expect(typo.size == Typography.minSize + 1)
        }
    }

    @Test func recoversFromCorruptStoredDefaults() {
        withFreshDefaults { defaults in
            defaults.set("unknown_style", forKey: "PCodeTypographyStyle")
            defaults.set("ultra_light", forKey: "PCodeTypographyWeight")
            defaults.set(-5.0, forKey: "PCodeTypographySize")

            let typo = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(typo.style == .sansAndMono)
            #expect(typo.weight == .medium)
            #expect(typo.size == Typography.defaultSize)
        }
    }

    @Test func resetRestoresDefaults() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: true)
            typo.style = .mono
            typo.size = 19
            typo.weight = .bold
            typo.reset()

            #expect(typo.style == .sansAndMono)
            #expect(typo.size == Typography.defaultSize)
            #expect(typo.weight == .medium)
        }
    }

    @Test func proseWidthPersistsClampsAndResets() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(typo.proseWidth == Typography.defaultProseWidth)
            typo.proseWidth = 150
            #expect(Typography(defaults: defaults, codeFamilyAvailable: true).proseWidth == 150)
            #expect(typo.snapshot.proseWidth == 150)
            typo.proseWidth = 5
            #expect(typo.proseWidth == Typography.minProseWidth)
            typo.proseWidth = .nan
            #expect(typo.proseWidth == Typography.defaultProseWidth)
            typo.proseWidth = 900
            typo.reset()
            #expect(typo.proseWidth == Typography.defaultProseWidth)
        }
    }

    @Test func emphasisWeightStepsUpFromBaseWeight() {
        // The faces Avenir really has, not the weights asked for: it has no semibold.
        for weight in Typography.Weight.allCases {
            let typography = TypographySnapshot(
                style: .sansAndMono, size: 15, weight: weight, codeFamilyAvailable: false, proseFamily: "Avenir")
            let base = NSFontManager.shared.weight(of: typography.proseNSFont())
            let bold = NSFontManager.shared.weight(of: typography.proseNSFont(weight: weight.nsEmphasisWeight))
            #expect(bold >= base + (weight == .bold ? 1 : 4), "\(weight): \(base) -> \(bold)")
        }
    }

    @Test(arguments: [(NSColor.black, NSColor.white), (.white, .darkGray)])
    func boldAndHeadingsStepPastTheProseInk(background: NSColor, foreground: NSColor) throws {
        let theme = TranscriptTheme.make(background: background, foreground: foreground)
        let typography = TypographySnapshot(style: .sansAndMono, size: 15, weight: .medium, codeFamilyAvailable: false)
        func ink(_ word: String, in markdown: String, theme: TranscriptTheme) throws -> NSColor {
            let text = TranscriptMarkdown.attributedString(forProse: markdown, typography: typography, theme: theme)
            let range = (text.string as NSString).range(of: word)
            try #require(range.location != NSNotFound)
            return try #require(text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor)
        }
        func contrast(_ color: NSColor) throws -> Double {
            try #require(ThemeRGB(nsColor: color)).contrast(with: #require(ThemeRGB(nsColor: background)))
        }

        let prose = try ink("plain", in: "plain **bold**", theme: theme)
        let bold = try ink("bold", in: "plain **bold**", theme: theme)
        #expect(try contrast(bold) > contrast(prose) * 1.1)
        #expect(try contrast(bold) > contrast(theme.foreground) * 1.1)
        #expect(try ink("Title", in: "#### Title", theme: theme) == bold)
        #expect(try ink("link", in: "**[link](https://example.com)**", theme: theme) == theme.linkColor)
        #expect(try ink("plain", in: "> plain **bold**", theme: theme) == theme.secondaryForeground)
        #expect(try ink("bold", in: "> plain **bold**", theme: theme) == theme.prose)
        #expect(try ink("Title", in: "> ## Title", theme: theme) == theme.prose)

        // Thinking and notes are dimmed on purpose; bold there must not light up.
        let muted = ThinkingCardView.mutedTheme(theme)
        #expect(try ink("bold", in: "plain **bold**", theme: muted) == muted.foreground)
    }

    @Test func resetSizePreservesStyleAndWeight() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: true)
            typo.style = .mono
            typo.weight = .bold
            typo.size = 19

            typo.resetSize()
            #expect(typo.size == Typography.defaultSize)
            #expect(typo.style == .mono)
            #expect(typo.weight == .bold)
        }
    }

    @Test func diffCodeFontIsDenserAndScalesWithTypographySize() {
        withFreshDefaults { defaults in
            let typo = Typography(defaults: defaults, codeFamilyAvailable: false)
            let defaultSnap = typo.snapshot
            let defaultDiffPt = defaultSnap.diffCodeNSFont().pointSize
            let defaultCodePt = defaultSnap.codeNSFont(scale: defaultSnap.codeBlockScale).pointSize
            #expect(defaultDiffPt < defaultCodePt)

            typo.increaseSize()
            typo.increaseSize()
            #expect(typo.snapshot.diffCodeNSFont().pointSize > defaultDiffPt)

            typo.size = Typography.minSize
            #expect(typo.snapshot.diffCodeNSFont().pointSize >= 9.5)
        }
    }

    @Test func fontSizeShortcutMatchesExpectedCombosOnly() {
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "=", modifierFlags: .command) == .increase)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "+", modifierFlags: [.command, .shift]) == .increase)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "=", modifierFlags: [.command, .shift]) == .increase)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "+", modifierFlags: [.command, .numericPad]) == .increase)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "-", modifierFlags: .command) == .decrease)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "-", modifierFlags: [.command, .numericPad]) == .decrease)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "0", modifierFlags: .command) == .reset)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "0", modifierFlags: [.command, .numericPad]) == .reset)

        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "-", modifierFlags: [.command, .shift]) == nil)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "=", modifierFlags: [.command, .option]) == nil)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "0", modifierFlags: [.command, .shift]) == nil)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "=", modifierFlags: []) == nil)
        #expect(FontSizeShortcut.match(charactersIgnoringModifiers: "a", modifierFlags: .command) == nil)
    }

    @Test func persistsAndResetsCustomFontFamilies() {
        withFreshDefaults { defaults in
            let first = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(first.proseFamily == nil)
            #expect(first.codeFamily == nil)

            first.proseFamily = "Helvetica Neue"
            first.codeFamily = "Menlo"

            let reloaded = Typography(defaults: defaults, codeFamilyAvailable: true)
            #expect(reloaded.proseFamily == "Helvetica Neue")
            #expect(reloaded.codeFamily == "Menlo")

            // Whitespace-only values normalize back to nil.
            reloaded.proseFamily = "   "
            reloaded.codeFamily = ""
            #expect(reloaded.proseFamily == nil)
            #expect(reloaded.codeFamily == nil)

            reloaded.proseFamily = "Georgia"
            reloaded.codeFamily = "Menlo"
            reloaded.reset()
            #expect(reloaded.proseFamily == nil)
            #expect(reloaded.codeFamily == nil)
        }
    }

    @Test func resolvesInstalledSystemFontFamiliesWithoutFallbackToHelvetica() {
        let menlo = TypographySnapshot.resolveFamilyNSFont(
            family: "Menlo", size: 14, weight: .medium, italic: false)
        #expect(menlo != nil)
        #expect(menlo?.familyName == "Menlo")

        let menloBold = TypographySnapshot.resolveFamilyNSFont(
            family: "Menlo", size: 14, weight: .bold, italic: false)
        #expect(menloBold != nil)
        #expect(menloBold?.familyName == "Menlo")

        let missing = TypographySnapshot.resolveFamilyNSFont(
            family: "DefinitelyNotARealFontFamilyXYZ", size: 14, weight: .regular, italic: false)
        #expect(missing == nil)
    }

    @Test func enumeratesSystemAndMonospaceFontFamilies() {
        let all = Typography.availableSystemFontFamilies()
        let mono = Typography.availableMonospaceFontFamilies()
        #expect(!all.isEmpty)
        #expect(!mono.isEmpty)
        #expect(all.allSatisfy { !$0.hasPrefix(".") })
        #expect(mono.contains("Menlo"))
        #expect(Typography.cachedSystemFontFamilies != nil)
    }

    @Test func systemFontCacheScansOnceAndSupportsInvalidation() async {
        let cache = Typography.SystemFontCache()
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let scanner: @Sendable () -> (all: [String], monospace: [String]) = {
            scans.withLock { $0 += 1 }
            return (all: ["Avenir", "Menlo"], monospace: ["Menlo"])
        }

        #expect(cache.cached == nil)
        let first = await cache.load(scanner: scanner)
        let second = await cache.load(scanner: scanner)
        let sync = cache.discover(scanner: scanner)
        #expect(first == Typography.DiscoveredFontFamilies(all: ["Avenir", "Menlo"], monospace: ["Menlo"]))
        #expect(second == first)
        #expect(sync == first)
        #expect(cache.cached == first)
        #expect(scans.withLock { $0 } == 1)

        cache.invalidate()
        #expect(cache.cached == nil)
        _ = cache.discover(scanner: scanner)
        #expect(scans.withLock { $0 } == 2)
    }

    @Test func generatesGhosttyOverrideConfigText() {
        let bundled = Typography.ghosttyOverrideConfigText(codeFamily: nil, codeFamilyAvailable: true)
        #expect(bundled.contains("font-family = \"\""))
        #expect(bundled.contains("font-family-bold = \"\""))
        #expect(bundled.contains("font-style = default"))
        #expect(bundled.contains("font-style-bold = default"))
        #expect(bundled.contains("font-family = \"JetBrains Mono\""))
        #expect(bundled.contains("font-size = 16"))
        #expect(bundled.contains("drag-handle = never\n"))

        let custom = Typography.ghosttyOverrideConfigText(codeFamily: "Menlo", codeFamilyAvailable: true)
        #expect(custom.contains("font-family = \"Menlo\""))
        #expect(!custom.contains("JetBrains Mono"))

        let sanitized = Typography.ghosttyOverrideConfigText(
            codeFamily: "My \"Quoted\" Font\nInjected", codeFamilyAvailable: true)
        #expect(sanitized.contains("font-family = \"My Quoted FontInjected\""))
    }

    @Test func pickFontsReflectTypographySnapshot() {
        let monoSnap = TypographySnapshot(
            style: .mono, size: 16, weight: .regular, codeFamilyAvailable: false, codeFamily: "Menlo")
        let fonts = PickFonts(typography: monoSnap)
        #expect(fonts.regular.familyName == "Menlo")
        #expect(abs(fonts.regular.pointSize - 16) < 0.01)
        #expect(abs(fonts.small.pointSize - 16 * PickFonts.smallScale) < 0.01)
    }
}
