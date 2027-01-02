import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// Focused unit tests for Round 2 & Round 3 Settings Core audit fixes.
@MainActor
struct SettingsAuditCoreTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeSettingsAuditCoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: - B3: Conductor model blur/disappear commit deduplication

    @Test func conductorModelCommitDeduplicatesUnchangedAndTrimsEdits() {
        #expect(GeneralSettingsPane.normalizedConductorModelEdit(draft: "", lastSaved: "") == nil)
        #expect(GeneralSettingsPane.normalizedConductorModelEdit(draft: "   ", lastSaved: "") == nil)
        #expect(
            GeneralSettingsPane.normalizedConductorModelEdit(
                draft: "  anthropic:claude-sonnet-4-6  ",
                lastSaved: "anthropic:claude-sonnet-4-6"
            ) == nil
        )
        #expect(
            GeneralSettingsPane.normalizedConductorModelEdit(
                draft: "  anthropic:claude-sonnet-4-6 ",
                lastSaved: ""
            ) == "anthropic:claude-sonnet-4-6"
        )
        #expect(
            GeneralSettingsPane.normalizedConductorModelEdit(
                draft: "   ",
                lastSaved: "anthropic:claude-sonnet-4-6"
            ) == ""
        )
    }

    // MARK: - ST3: ⌘F focus request & menu validation

    @Test func settingsSearchFocusRespondsToFindMenuActions() {
        let focus = SettingsSearchFocus()
        #expect(focus.requestCount == 0)
        focus.requestFocus()
        #expect(focus.requestCount == 1)

        let before = SettingsSearchFocus.shared.requestCount
        SettingsController.shared.find(nil)
        #expect(SettingsSearchFocus.shared.requestCount == before + 1)

        let showFind = NSMenuItem(
            title: "Find...",
            action: #selector(SettingsController.performFindPanelAction(_:)),
            keyEquivalent: "f"
        )
        showFind.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        #expect(SettingsController.shared.validateMenuItem(showFind))
        SettingsController.shared.performFindPanelAction(showFind)
        #expect(SettingsSearchFocus.shared.requestCount == before + 2)

        let findNext = NSMenuItem(
            title: "Find Next",
            action: #selector(SettingsController.performFindPanelAction(_:)),
            keyEquivalent: "g"
        )
        findNext.tag = Int(NSTextFinder.Action.nextMatch.rawValue)
        #expect(!SettingsController.shared.validateMenuItem(findNext))
        SettingsController.shared.performFindPanelAction(findNext)
        #expect(SettingsSearchFocus.shared.requestCount == before + 2)
    }

    // MARK: - ST5 & ST6 & ST2: Notifications disabled reasons and Restore Defaults

    @Test func notificationDisabledReasonsNameTheirParentToggle() {
        #expect(NotificationSettings.questionPanelDisabledReason(questions: true) == nil)
        #expect(NotificationSettings.questionPanelDisabledReason(questions: false)?.contains("Questions and approvals") == true)

        #expect(NotificationSettings.questionPositionDisabledReason(questions: true, questionPanel: true) == nil)
        #expect(
            NotificationSettings.questionPositionDisabledReason(questions: false, questionPanel: true)?
                .contains("Questions and approvals") == true
        )
        #expect(
            NotificationSettings.questionPositionDisabledReason(questions: true, questionPanel: false)?
                .contains("Show questions over any app") == true
        )

        #expect(NotificationSettings.backgroundOnlyDisabledReason(native: true) == nil)
        #expect(NotificationSettings.backgroundOnlyDisabledReason(native: false)?.contains("Send macOS notifications") == true)

        #expect(NotificationSettings.inAppSectionDisabledReason(inApp: true) == nil)
        #expect(NotificationSettings.inAppSectionDisabledReason(inApp: false)?.contains("Show in-app notifications") == true)

        #expect(NotificationSettings.nativeSectionDisabledReason(native: true) == nil)
        #expect(NotificationSettings.nativeSectionDisabledReason(native: false)?.contains("Send macOS notifications") == true)
    }

    @Test func notificationResetDefaultsClearsAllKeysAndLegacyMode() {
        let defaults = freshDefaults()
        #expect(NotificationSettings.isAtDefaults(in: defaults))

        defaults.set(false, forKey: NotificationSettings.inAppKey)
        defaults.set(false, forKey: NotificationSettings.nativeKey)
        defaults.set(false, forKey: NotificationSettings.questionPanelKey)
        defaults.set(true, forKey: NotificationSettings.questionsCenteredKey)
        defaults.set(false, forKey: NotificationSettings.soundsKey)
        defaults.set(true, forKey: NotificationSettings.infoKey)
        defaults.set(NotificationSettings.Position.bottomLeft.rawValue, forKey: NotificationSettings.positionKey)
        defaults.set(15, forKey: NotificationSettings.durationKey)
        defaults.set("inAppOnly", forKey: "PCodeNotificationMode")
        #expect(!NotificationSettings.isAtDefaults(in: defaults))

        NotificationSettings.resetDefaults(in: defaults)
        #expect(NotificationSettings.isAtDefaults(in: defaults))
        let reloaded = NotificationSettings(defaults: defaults)
        #expect(reloaded.inApp)
        #expect(reloaded.native)
        #expect(reloaded.sounds)
        #expect(reloaded.position == .topRight)
        #expect(!reloaded.allows("info"))
    }

    // MARK: - ST2: Speech & Memory Restore Defaults helpers

    @Test func speechResetDefaultsPreservesCustomTermsAndCorrections() {
        let defaults = freshDefaults()
        let prefs = SpeechPreferences(defaults: defaults)
        let hold = DictationHoldKeyPreferences(defaults: defaults)

        #expect(SpeechSettingsPane.isAtDefaults(prefs: prefs, holdPrefs: hold))

        prefs.addTerm("chezmoi")
        prefs.addCorrection(heard: "gosti", meant: "Ghostty", contextual: false)
        // Custom vocabulary/corrections do not count as non-default preferences.
        #expect(SpeechSettingsPane.isAtDefaults(prefs: prefs, holdPrefs: hold))

        prefs.provider = .assemblyAI
        prefs.livePreview = false
        prefs.maxMinutes = 20
        prefs.cleanup = false
        prefs.waveformStyle = .wave
        prefs.keepDictations = true
        hold.holdKey = .option
        hold.everywhere = true
        #expect(!SpeechSettingsPane.isAtDefaults(prefs: prefs, holdPrefs: hold))

        SpeechSettingsPane.resetDefaults(prefs: prefs, holdPrefs: hold)
        #expect(SpeechSettingsPane.isAtDefaults(prefs: prefs, holdPrefs: hold))
        #expect(prefs.provider == .apple)
        #expect(prefs.livePreview)
        #expect(prefs.maxMinutes == 5)
        #expect(prefs.cleanup)
        #expect(prefs.waveformStyle == .bars)
        #expect(!prefs.keepDictations)
        #expect(hold.holdKey == .quickKeys)
        #expect(!hold.everywhere)
        // User vocabulary and learned corrections stay intact.
        #expect(prefs.customTerms == ["chezmoi"])
        #expect(prefs.corrections.count == 1)
    }

    @Test func memorySavingDefaultsCheckCoversAllProfiles() {
        let base = Profile.defaultProfile
        var work = Profile(name: "Work")
        #expect(MemorySettingsPane.isSavingAtDefaults(profiles: [base, work]))

        work.memorySaving = .auto
        #expect(!MemorySettingsPane.isSavingAtDefaults(profiles: [base, work]))

        work.memorySaving = .standard
        work.ownMemory = true
        #expect(!MemorySettingsPane.isSavingAtDefaults(profiles: [base, work]))

        work.ownMemory = false
        #expect(MemorySettingsPane.isSavingAtDefaults(profiles: [base, work]))
    }

    // MARK: - R3-5: Disabled notification explanation stays readable outside .disabled(...)

    @Test func disabledToggleExplanationKeepsFullDetailOpacity() throws {
        let reason = try #require(NotificationSettings.backgroundOnlyDisabledReason(native: false))
        #expect(SettingLabel.titleOpacity(dimmed: false) == 1)
        #expect(SettingLabel.titleOpacity(dimmed: true) == SettingsToggleDimming.disabledOpacity)
        #expect(SettingLabel.detailOpacity == 1)

        let label = SettingLabel(
            "Only when Pcode is in the background",
            detail: reason,
            dimmedTitle: true
        )
        #expect(label.dimmedTitle)
        #expect(label.detail == reason)
        #expect(label.detailSymbol == nil)

        let plainRow = SettingsToggleRow(
            title: "Only when Pcode is in the background",
            isOn: .constant(true),
            disabled: false,
            detail: nil
        )
        let disabledRow = SettingsToggleRow(
            title: "Only when Pcode is in the background",
            isOn: .constant(true),
            disabled: true,
            detail: reason
        )
        let plainSize = NSHostingView(rootView: plainRow.frame(width: 440)).fittingSize
        let disabledSize = NSHostingView(rootView: disabledRow.frame(width: 440)).fittingSize
        #expect(plainSize.height > 0)
        #expect(disabledSize.height > plainSize.height)
    }

    @Test func notificationSettingsKeepsDisabledReasonsOutsideDisabledModifiers() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = here.appendingPathComponent("../Sources/NotificationSettings.swift").standardizedFileURL
        let source = try String(contentsOf: file, encoding: .utf8)
        let range = NSRange(source.startIndex..., in: source)

        #expect(source.contains("SettingsToggleRow("))
        #expect(source.contains("dimmedTitle: positionDisabled"))

        // Neither row labels nor section footers carrying a disabled reason may sit inside `.disabled(...)`.
        let disabledRowPattern = try NSRegularExpression(
            pattern: #"SettingLabel\([^}]*DisabledReason[^}]*\}\s*(?:\.padding\([^)]*\)\s*)?\.disabled\("#,
            options: [.dotMatchesLineSeparators]
        )
        #expect(disabledRowPattern.firstMatch(in: source, range: range) == nil)

        let disabledSectionPattern = try NSRegularExpression(
            pattern: #"footer:\s*\{\s*if let[^\n]*DisabledReason[^\n]*\{[^}]*\}\s*\}\s*\.disabled\("#,
            options: [.dotMatchesLineSeparators]
        )
        #expect(disabledSectionPattern.firstMatch(in: source, range: range) == nil)
    }

    // MARK: - R3-6: Shortcut conflict & refusal warning contrast in Light and Dark modes

    private func srgbContrast(_ a: NSColor, _ b: NSColor) throws -> Double {
        let ca = try #require(a.usingColorSpace(.sRGB))
        let cb = try #require(b.usingColorSpace(.sRGB))
        func luminance(_ color: NSColor) -> Double {
            func linear(_ v: CGFloat) -> Double {
                v <= 0.04045 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent)
                + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        let (low, high) = (min(luminance(ca), luminance(cb)), max(luminance(ca), luminance(cb)))
        return (high + 0.05) / (low + 0.05)
    }

    @Test func shortcutWarningColorMeetsWCAGContrastInLightAndDarkModes() throws {
        let lightCard = NSColor(
            srgbRed: CGFloat(0xF7) / 255, green: CGFloat(0xF7) / 255, blue: CGFloat(0xF7) / 255, alpha: 1
        )
        let darkCard = NSColor(
            srgbRed: CGFloat(0x28) / 255, green: CGFloat(0x2C) / 255, blue: CGFloat(0x34) / 255, alpha: 1
        )

        #expect(ShortcutsSettingsPane.warningSymbol == "exclamationmark.triangle.fill")
        let warningLabel = SettingLabel(
            "Answer Question",
            detail: "macOS refused it; another app may already use it",
            detailColor: ShortcutsSettingsPane.warningColor,
            detailSymbol: ShortcutsSettingsPane.warningSymbol
        )
        #expect(warningLabel.detailSymbol == "exclamationmark.triangle.fill")
        #expect(NSHostingView(rootView: warningLabel.frame(width: 360)).fittingSize.height > 0)

        for palette in [AppPalette.standard] + AppPalette.all {
            let lightColor = ShortcutsSettingsPane.warningColor.resolved(isDark: false, palette: palette)
            let darkColor = ShortcutsSettingsPane.warningColor.resolved(isDark: true, palette: palette)
            let lightContrast = try srgbContrast(lightColor, lightCard)
            let darkContrast = try srgbContrast(darkColor, darkCard)
            #expect(lightContrast >= 4.5, "\(palette.id) light contrast \(lightContrast) < 4.5")
            #expect(darkContrast >= 4.5, "\(palette.id) dark contrast \(darkContrast) < 4.5")
        }

        let fallbackLight = ShortcutsSettingsPane.warningColor.resolved(isDark: false, palette: nil)
        #expect(try srgbContrast(fallbackLight, lightCard) >= 4.5)
    }
}
