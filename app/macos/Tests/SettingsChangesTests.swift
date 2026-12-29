import Foundation
import Testing
@testable import Pcode

@MainActor
struct SettingsChangesTests {
    /// Settings saved nowhere else: an empty defaults suite and an empty config folder.
    private final class Scratch {
        let name = "PCodeSettingsChangesTests.\(UUID())"
        let defaults: UserDefaults
        let folder: URL
        var environment: [String: String] { ["PCODE_CONFIG_DIR": folder.path] }

        init() throws {
            defaults = try #require(UserDefaults(suiteName: name))
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        deinit {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }

        @MainActor func changes(
            profiles: [Profile] = [.defaultProfile], spill: SettingsChanges.QuotaSpill = .init()
        ) -> [SettingsChange] {
            SettingsChanges.current(.init(
                defaults: defaults, environment: environment, profiles: profiles, spill: spill))
        }
    }

    private func diff(_ changes: [SettingsChange]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: changes.map { ($0.id, "\($0.defaultValue) → \($0.value)") })
    }

    @Test func nothingIsChangedOnANewInstall() throws {
        #expect(try Scratch().changes() == [])
    }

    @Test func listsWhatTheUserChangedInEveryStore() throws {
        let scratch = try Scratch()
        Typography(defaults: scratch.defaults, codeFamilyAvailable: true).size = 18
        TranscriptPreferences(defaults: scratch.defaults).groupTools = false
        SpeechPreferences(defaults: scratch.defaults).cleanup = false
        ShortcutStore(defaults: scratch.defaults).set(nil, for: .openInEditor)
        scratch.defaults.set(ComposerStyle.pill.rawValue, forKey: ComposerStyle.key)
        scratch.defaults.set(false, forKey: NotificationSettings.soundsKey)
        ViSettings(enabled: true, leader: " ", escapeSequence: "jj")
            .save(over: ViSettings(), environment: scratch.environment)
        Preferences.set("sandbox", value: "on", environment: scratch.environment)
        Preferences.set("paced_scrollback", value: "off", environment: scratch.environment)
        try Data(#"{"max_concurrent": 0}"#.utf8)
            .write(to: scratch.folder.appendingPathComponent(AgentSettings.filename))
        var work = Profile(name: "Work")
        work.memorySaving = .auto

        let changes = scratch.changes(profiles: [.defaultProfile, work], spill: .init(enabled: true, reserve: 50))
        #expect(diff(changes) == [
            "general.sandbox#Sandbox new sessions": "Off → On",
            "appearance.size#Text size": "16 pt → 18 pt",
            "transcript.groupTools#Group tool calls": "On → Off",
            "transcript.pace#Streaming pace": "Typed → Off",
            "editor.keyBindings#Key bindings": "Emacs → Vi",
            "editor.composerStyle#Composer style": "Classic → Pill",
            "editor.leader#Leader key": "Off → Space",
            "editor.escape#Leave insert mode": "Escape → Escape or jj",
            "speech.cleanup#Fix names and filler words": "On → Off",
            "shortcuts.openInEditor#Open in external editor": "⌘O → None",
            "agents.concurrency#Max concurrent workers": "10 → Unlimited",
            "agents.advanced.spill#Quota Spill": "Off → On",
            "agents.advanced.spill#Quota Spill reserve": "20% → 50%",
            "memory.saving#When agents save": "Always ask → Work: Save without asking",
            "notifications.sounds#Play sounds": "On → Off",
        ])
        // The order of the sidebar.
        let panes = SettingsPane.groups.flatMap { $0 }
        let order = changes.compactMap { panes.firstIndex(of: $0.entry.pane) }
        #expect(order == order.sorted())
    }

    /// Saving a default, or changing a setting and changing it back, isn't a change.
    @Test func aSettingBackAtItsDefaultDropsOff() throws {
        let scratch = try Scratch()
        let type = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        type.weight = .bold
        #expect(scratch.changes().map(\.entry.id) == ["appearance.weight"])
        type.weight = .medium
        type.proseFamily = Typography.defaultProseFamily
        scratch.defaults.set(true, forKey: NotificationSettings.badgeKey)
        #expect(scratch.changes() == [])
    }

    @Test func effectTuningSharesARowAndHidesWithItsSliders() throws {
        let scratch = try Scratch()
        let prefs = TranscriptPreferences(defaults: scratch.defaults)
        prefs.revealParams.featherWidth = 100
        #expect(scratch.changes() == [], "the sliders aren't drawn while no effect is on")
        prefs.revealBlurRise = true
        prefs.revealEffectOnBlocks = true
        let changes = scratch.changes()
        #expect(changes.map(\.title) == ["Blur and rise", "Also on diffs, code and tool output", "Effect tuning"])
        #expect(Set(changes.map(\.id)).count == 3)
        #expect(SettingsChanges.matching("tuning", in: changes).map(\.title) == ["Blur and rise", "Effect tuning"])

        Preferences.set("paced_scrollback", value: "off", environment: scratch.environment)
        #expect(!scratch.changes().map(\.title).contains("Effect tuning"))
    }

    /// Only what its pane shows: effort a chain ignores isn't listed, a dark canvas behind System is.
    @Test func hiddenPartsOfASettingFollowItsPane() throws {
        let scratch = try Scratch()
        let agents = scratch.folder.appendingPathComponent(AgentSettings.filename)
        try Data(#"{"model": "chain:fast", "worker_effort": "high"}"#.utf8).write(to: agents)
        #expect(scratch.changes().map(\.value) == ["chain:fast"])
        try FileManager.default.removeItem(at: agents)
        Typography(defaults: scratch.defaults, codeFamilyAvailable: true).darkCanvas = .softDark
        #expect(diff(scratch.changes()) == ["appearance.darkColors#Dark background": "Dark → Soft Dark"])

        let type = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        type.darkCanvas = .dark
        type.lightPalette = .rose
        type.darkPalette = .jade
        #expect(diff(scratch.changes()) == [
            "appearance.lightColors#Light colors": "Ember → Rose", "appearance.darkColors#Dark colors": "Violet → Jade",
        ])
        type.canvasMode = .softDark
        #expect(scratch.changes().map(\.value) == ["Soft Dark", "Rose", "Jade"])
    }

    @Test func searchNarrowsTheChanges() throws {
        let scratch = try Scratch()
        scratch.defaults.set(false, forKey: NotificationSettings.soundsKey)
        scratch.defaults.set(true, forKey: HistoryStore.doneAfterReadingKey)
        let changes = scratch.changes()
        #expect(SettingsChanges.matching(" ", in: changes) == changes)
        #expect(SettingsChanges.matching("sound", in: changes).map(\.entry.id) == ["notifications.sounds"])
        #expect(SettingsChanges.matching("zzqx", in: changes) == [])
    }

    /// Reading must not write: the list reads again on every change to the defaults.
    @Test func readingChangesNothing() throws {
        let scratch = try Scratch()
        _ = scratch.changes()
        #expect((scratch.defaults.persistentDomain(forName: scratch.name) ?? [:]).isEmpty)
    }

    @Test func windowAppearanceSystemNormalizedAsDefault() throws {
        let scratch = try Scratch()
        #expect(SettingsChanges.normalizedWindowAppearance(.system) == nil)
        #expect(SettingsChanges.normalizedWindowAppearance(nil) == nil)
        #expect(SettingsChanges.normalizedWindowAppearance(.light) == .light)
        #expect(SettingsChanges.normalizedWindowAppearance(.dark) == .dark)

        let type = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        type.canvasMode = .light
        #expect(scratch.changes().map(\.entry.id) == ["appearance.windowAppearance"])
        type.canvasMode = .system
        #expect(scratch.changes() == [], "toggling System → Light → System must not show as changed")
    }

    @Test func resetRestoresIndividualSettingsAcrossStores() throws {
        let scratch = try Scratch()
        Preferences.set("sandbox", value: "on", environment: scratch.environment)
        Conductor.saveModel("anthropic:claude-sonnet-4-6", environment: scratch.environment)
        Typography(defaults: scratch.defaults, codeFamilyAvailable: true).size = 18
        Typography(defaults: scratch.defaults, codeFamilyAvailable: true).canvasMode = .light
        TranscriptPreferences(defaults: scratch.defaults).groupTools = false
        Preferences.set("paced_scrollback", value: "off", environment: scratch.environment)
        ViSettings(enabled: true, leader: " ", escapeSequence: "jj")
            .save(over: ViSettings(), environment: scratch.environment)
        SpeechPreferences(defaults: scratch.defaults).cleanup = false
        ShortcutStore(defaults: scratch.defaults).set(nil, for: .openInEditor)
        GlobalHotkeys(defaults: scratch.defaults, live: false).set(nil, for: .question)
        QuickKeysStore(defaults: scratch.defaults).trigger = .option
        try Data(#"{"max_concurrent": 0}"#.utf8)
            .write(to: scratch.folder.appendingPathComponent(AgentSettings.filename))
        Preferences.set(BrowserChoice.key, value: BrowserChoice.chromeApp, environment: scratch.environment)
        LSPConfigStore.saveOverrides(
            [LSPServerOverride(id: "go", isEnabled: false)],
            defaults: scratch.defaults,
            notificationCenter: NotificationCenter())
        scratch.defaults.set(false, forKey: NotificationSettings.soundsKey)

        let initial = scratch.changes()
        #expect(initial.count >= 14)

        // Reset one setting at a time and confirm each disappears without touching the rest.
        for change in initial {
            let beforeCount = scratch.changes().count
            #expect(SettingsChanges.reset(change, defaults: scratch.defaults, environment: scratch.environment))
            let remaining = scratch.changes()
            #expect(!remaining.contains(where: { $0.id == change.id }), "\(change.id) should drop off after reset")
            #expect(remaining.count < beforeCount)
        }
        #expect(scratch.changes().isEmpty)
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).windowAppearance == nil)
    }
}
