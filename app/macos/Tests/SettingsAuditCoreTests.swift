import AppKit
import Foundation
import Testing
@testable import Pcode

/// Focused unit tests for Round 2 Settings Core audit fixes (B3, ST2, ST3, ST5, ST6).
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

        prefs.cleanup = false
        prefs.waveformStyle = .wave
        prefs.keepDictations = true
        hold.holdKey = .option
        hold.everywhere = true
        #expect(!SpeechSettingsPane.isAtDefaults(prefs: prefs, holdPrefs: hold))

        SpeechSettingsPane.resetDefaults(prefs: prefs, holdPrefs: hold)
        #expect(SpeechSettingsPane.isAtDefaults(prefs: prefs, holdPrefs: hold))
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
}
