import AppKit
import Combine
import SwiftUI

/// One setting that isn't at its default, and the Settings row that changes it.
struct SettingsChange: Equatable, Identifiable {
    /// The row to open.
    let entry: SettingsSearch.Entry
    let title: String
    let value: String
    let defaultValue: String

    /// Two changes can open the same row (Effect Tuning has no row of its own).
    var id: String { "\(entry.id)#\(title)" }
}

/// The settings that differ from their defaults, for the Settings sidebar's Changed filter.
///
/// Read afresh from what is saved, not from the live stores, and compared as the text shown.
/// Where a store takes its `UserDefaults`, its default is what it reads from an empty one, so
/// defaults aren't written down again here. Things with no default to differ from are left out:
/// logins, folders, secrets, MCP servers, dictation terms, and the model new sessions start on.
@MainActor
enum SettingsChanges {
    @MainActor
    struct Saved {
        let defaults: UserDefaults
        let environment: [String: String]
        /// `preferences.json`, read once.
        let preferences: [String: Any]
        let profiles: [Profile]
        let spill: QuotaSpill

        init(
            defaults: UserDefaults = .standard,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            profiles: [Profile]? = nil,
            spill: QuotaSpill? = nil
        ) {
            self.defaults = defaults
            self.environment = environment
            preferences = Preferences.load(environment: environment)
            self.profiles = profiles ?? ProfileStore.shared.profiles
            self.spill = spill ?? QuotaSpill(ImplementationRouting.shared)
        }
    }

    struct QuotaSpill {
        var enabled = false
        var models = ImplementationRouting.preferredWorkers
        var reserve = ImplementationRouting.defaultReserve
    }

    /// Never written to, so every store reads its defaults from it.
    private static let untouched = UserDefaults(suiteName: "com.pcode.settings.untouched")!

    /// In the order of the Settings sidebar and its panes.
    static func current(_ source: Saved? = nil) -> [SettingsChange] {
        let saved = source ?? Saved()
        var list = Builder()
        addGeneral(&list, saved)
        addAppearance(&list, saved)
        addTranscript(&list, saved)
        addEditor(&list, saved)
        addSpeech(&list, saved)
        addShortcuts(&list, saved)
        addAgents(&list, saved)
        addSurroundings(&list, saved)
        addNotifications(&list, saved)

        let entries = SettingsSearch.entries
        let byAnchor = Dictionary(uniqueKeysWithValues: entries.enumerated().compactMap { offset, entry in
            entry.anchor.map { ($0, (offset, entry)) }
        })
        // A row the index leaves out isn't drawn either, such as global shortcuts outside workspace mode.
        return list.found
            .compactMap { item in byAnchor[item.anchor].map { ($0.0, $0.1, item) } }
            .sorted { $0.0 < $1.0 }
            .map { _, entry, item in
                SettingsChange(
                    entry: entry, title: item.title ?? entry.title, value: item.value, defaultValue: item.defaultValue)
            }
    }

    /// `changes` matching a sidebar search, in the same order; all of them for an empty query.
    static func matching(_ query: String, in changes: [SettingsChange]) -> [SettingsChange] {
        let terms = PickMatch.terms(query)
        guard !terms.isEmpty else { return changes }
        return changes.filter { change in
            SettingsSearch.score(change.entry, terms: terms) != nil
                || CommandPalette.score(
                    SettingsSearch.searchTerms(terms), title: change.title, details: [], fuzzy: false) != nil
        }
    }

    /// Posted after `reset(_:)` mutates a setting so panes with local `@State` can reload immediately.
    static let didReset = Notification.Name("PCodeSettingsChangesDidReset")

    /// Treat `.system` as equivalent to `nil` (default) so switching `System → Light → System`
    /// never appears as a changed setting.
    static func normalizedWindowAppearance(_ appearance: AppTheme.WindowAppearance?) -> AppTheme.WindowAppearance? {
        appearance == .system ? nil : appearance
    }

    /// Fires after a setting may have changed, here or in the terminal.
    static let updates: AnyPublisher<Void, Never> = {
        let center = NotificationCenter.default
        let posted = [
            UserDefaults.didChangeNotification, Preferences.didChange, AgentSettings.didChange,
            didReset, NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification,
        ].map { center.publisher(for: $0).map { _ in () }.eraseToAnyPublisher() }
        return Publishers.MergeMany(posted + [
            ProfileStore.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            ImplementationRouting.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ])
        .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
        .eraseToAnyPublisher()
    }()

    /// Reset a single changed setting back to its default. Returns `true` when recognized and applied.
    @discardableResult
    static func reset(
        _ change: SettingsChange,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        profileStore: ProfileStore? = nil,
        routing: ImplementationRouting? = nil
    ) -> Bool {
        guard let anchor = change.entry.anchor else { return false }
        let isLive = defaults === UserDefaults.standard
        let handled = resetGeneral(anchor, defaults: defaults, environment: environment, isLive: isLive)
            || resetAppearance(anchor, title: change.title, defaults: defaults, isLive: isLive)
            || resetTranscript(anchor, title: change.title, defaults: defaults, environment: environment, isLive: isLive)
            || resetEditor(anchor, defaults: defaults, environment: environment)
            || resetSpeech(anchor, defaults: defaults, isLive: isLive)
            || resetShortcuts(anchor, defaults: defaults, isLive: isLive)
            || resetAgents(anchor, title: change.title, defaults: defaults, environment: environment, routing: routing, isLive: isLive)
            || resetSurroundings(anchor, defaults: defaults, environment: environment, profileStore: profileStore, isLive: isLive)
            || resetNotifications(anchor, defaults: defaults)
        if handled && isLive {
            NotificationCenter.default.post(name: didReset, object: anchor)
        }
        return handled
    }

    private static func resetGeneral(
        _ anchor: String,
        defaults: UserDefaults,
        environment: [String: String],
        isLive: Bool
    ) -> Bool {
        switch anchor {
        case "general.sandbox":
            Preferences.set("sandbox", value: nil, environment: environment)
        case "general.menuBar":
            if isLive {
                StatusMenu.isEnabled = true
            } else {
                defaults.removeObject(forKey: StatusMenu.enabledKey)
            }
        case "general.doneAfter":
            if isLive {
                HistoryStore.saveDoneAfterDays(
                    SessionDone.defaultQuietDays,
                    open: WorkspaceController.existing?.workspace.resources.sessionHistory)
            } else {
                defaults.removeObject(forKey: "PCodeWorkspaceDoneAfterDays")
            }
        case "general.doneWhenDelivered":
            defaults.removeObject(forKey: HistoryStore.doneWhenDeliveredKey)
        case "general.doneAfterReading":
            defaults.removeObject(forKey: HistoryStore.doneAfterReadingKey)
        case "general.conductorModel":
            Conductor.saveModel("", environment: environment)
            if isLive {
                WorkspaceController.existing?.workspace.applyConductorDefaults(model: "")
            }
        case "general.conductorEffort":
            Conductor.saveEffort("default", environment: environment)
            if isLive {
                WorkspaceController.existing?.workspace.applyConductorDefaults(effort: "default")
            }
        case "general.conductorProfile":
            Conductor.saveProfileID(Profile.defaultID, environment: environment)
            if isLive {
                WorkspaceController.existing?.workspace.setConductorProfile(Profile.defaultID)
            }
        case "general.modelAccess":
            if isLive {
                ModelAccess.shared.mode = .off
            } else {
                defaults.removeObject(forKey: ModelAccess.defaultsKey)
            }
        case "general.keepAwake":
            if isLive {
                KeepAwake.shared.mode = .whileWorking
            } else {
                let keepAC = KeepAwake.savedOnlyOnACPower(defaults)
                defaults.removeObject(forKey: KeepAwake.modeDefaultsKey)
                defaults.set(keepAC, forKey: KeepAwake.onlyOnACPowerDefaultsKey)
            }
        case "general.keepAwakeOnAC":
            if isLive {
                KeepAwake.shared.onlyOnACPower = true
            } else {
                defaults.set(true, forKey: KeepAwake.onlyOnACPowerDefaultsKey)
            }
        default:
            return false
        }
        return true
    }

    private static func resetAppearance(
        _ anchor: String,
        title: String,
        defaults: UserDefaults,
        isLive: Bool
    ) -> Bool {
        guard anchor.hasPrefix("appearance.") else { return false }
        let typography = isLive ? Typography.shared : Typography(defaults: defaults, codeFamilyAvailable: true)
        switch anchor {
        case "appearance.windowAppearance":
            typography.windowAppearance = nil
        case "appearance.darkColors":
            if title == "Dark background" {
                typography.darkCanvas = .dark
            } else {
                typography.darkPalette = .defaultDark
            }
        case "appearance.lightColors":
            typography.lightPalette = .defaultLight
        case "appearance.matchesModel":
            typography.matchesModel = false
        case "appearance.proseColor":
            typography.proseColor = .defaultValue
        case "appearance.style":
            typography.style = .sansAndMono
        case "appearance.codeFont":
            typography.codeFamily = nil
        case "appearance.proseFont":
            typography.proseFamily = nil
        case "appearance.weight":
            typography.weight = .medium
        case "appearance.size":
            typography.size = Typography.defaultSize
        case "appearance.lineWidth":
            typography.proseWidth = Typography.defaultProseWidth
        default:
            return false
        }
        return true
    }

    private static func resetTranscript(
        _ anchor: String,
        title: String,
        defaults: UserDefaults,
        environment: [String: String],
        isLive: Bool
    ) -> Bool {
        guard anchor.hasPrefix("transcript.") else { return false }
        let prefs = isLive ? TranscriptPreferences.shared : TranscriptPreferences(defaults: defaults)
        let base = TranscriptPreferences(defaults: untouched)
        if anchor.hasPrefix("transcript.autoExpand.") {
            let raw = String(anchor.dropFirst("transcript.autoExpand.".count))
            guard let category = AutoExpand(rawValue: raw) else { return false }
            if base.autoExpand.contains(category) {
                prefs.autoExpand.insert(category)
            } else {
                prefs.autoExpand.remove(category)
            }
            return true
        }
        switch anchor {
        case "transcript.promptStyle":
            prefs.promptStyle = base.promptStyle
        case "transcript.activitySpinner":
            defaults.removeObject(forKey: ActivitySpinnerStyle.defaultsKey)
        case "transcript.groupTools":
            prefs.groupTools = base.groupTools
        case "transcript.foldSummaryFade":
            prefs.foldSummaryFade = base.foldSummaryFade
        case "transcript.demoteNotes":
            prefs.demoteNotes = base.demoteNotes
        case "transcript.foldThoughts":
            prefs.foldThoughts = base.foldThoughts
        case "transcript.foldFinishedWork":
            prefs.foldFinishedWork = base.foldFinishedWork
        case "transcript.foldSections":
            prefs.foldSections = base.foldSections
        case "transcript.pace":
            Preferences.set("paced_scrollback", value: nil, environment: environment)
        case "transcript.blurRise":
            prefs.revealBlurRise = base.revealBlurRise
        case "transcript.accentTint":
            prefs.revealEdgeTint = base.revealEdgeTint
        case "transcript.effectOnBlocks":
            if title == "Effect tuning" {
                prefs.revealParams = RevealEffectParams()
            } else {
                prefs.revealEffectOnBlocks = base.revealEffectOnBlocks
            }
        case "transcript.effectEdgeWidth":
            prefs.revealParams.featherWidth = RevealEffectParams().featherWidth
        case "transcript.effectBlur":
            prefs.revealParams.blurRadius = RevealEffectParams().blurRadius
        case "transcript.effectRise":
            prefs.revealParams.rise = RevealEffectParams().rise
        case "transcript.effectTint":
            prefs.revealParams.tintStrength = RevealEffectParams().tintStrength
        default:
            return false
        }
        return true
    }

    private static func resetEditor(
        _ anchor: String,
        defaults: UserDefaults,
        environment: [String: String]
    ) -> Bool {
        guard anchor.hasPrefix("editor.") else { return false }
        let current = ViSettings(preferences: Preferences.load(environment: environment))
        var updated = current
        switch anchor {
        case "editor.keyBindings":
            updated.enabled = false
            updated.save(over: current, environment: environment)
        case "editor.composerStyle":
            defaults.removeObject(forKey: ComposerStyle.key)
        case "editor.modelPlacement":
            defaults.removeObject(forKey: ModelPlacement.key)
        case "editor.leader":
            updated.leader = nil
            updated.save(over: current, environment: environment)
        case "editor.escape":
            updated.escapeSequence = nil
            updated.save(over: current, environment: environment)
        case "editor.wrappedRows":
            updated.wrappedRows = true
            updated.save(over: current, environment: environment)
        default:
            return false
        }
        return true
    }

    private static func resetSpeech(
        _ anchor: String,
        defaults: UserDefaults,
        isLive: Bool
    ) -> Bool {
        guard anchor.hasPrefix("speech.") else { return false }
        let prefs = isLive ? SpeechPreferences.shared : SpeechPreferences(defaults: defaults)
        let hold = isLive ? DictationHoldKeyPreferences.shared : DictationHoldKeyPreferences(defaults: defaults)
        switch anchor {
        case "speech.enabled": prefs.enabled = true
        case "speech.provider": prefs.provider = .apple
        case "speech.livePreview": prefs.livePreview = true
        case "speech.maxMinutes": prefs.maxMinutes = SpeechLimit.standard
        case "speech.cleanup": prefs.cleanup = true
        case "speech.waveformStyle": prefs.waveformStyle = .bars
        case "speech.builtInTerms": prefs.useBuiltInTerms = true
        case "speech.keepDictations": prefs.keepDictations = false
        case "speech.holdKey": hold.holdKey = .quickKeys
        case "speech.holdKeyEverywhere": hold.everywhere = false
        default: return false
        }
        return true
    }

    private static func resetShortcuts(
        _ anchor: String,
        defaults: UserDefaults,
        isLive: Bool
    ) -> Bool {
        guard anchor.hasPrefix("shortcuts.") else { return false }
        if anchor.hasPrefix("shortcuts.global.") {
            let id = String(anchor.dropFirst("shortcuts.global.".count))
            guard let action = GlobalAction.allCases.first(where: { $0.id == id }) else { return false }
            let globals = isLive ? GlobalHotkeys.shared : GlobalHotkeys(defaults: defaults, live: false)
            globals.reset(action)
            return true
        }
        if anchor.hasPrefix("shortcuts.quickKeys.") {
            let setting = String(anchor.dropFirst("shortcuts.quickKeys.".count))
            let quick = isLive ? QuickKeysStore.shared : QuickKeysStore(defaults: defaults)
            switch setting {
            case "trigger": quick.trigger = .control
            case "delay": quick.delay = QuickKeysStore.defaultDelay
            case "hints": quick.showsHints = true
            case "bindings": quick.resetBindings()
            default: return false
            }
            return true
        }
        let raw = String(anchor.dropFirst("shortcuts.".count))
        guard let action = ShortcutAction(rawValue: raw) else { return false }
        let store = isLive ? ShortcutStore.shared : ShortcutStore(defaults: defaults)
        store.reset(action)
        return true
    }

    private static func resetAgents(
        _ anchor: String,
        title: String,
        defaults: UserDefaults,
        environment: [String: String],
        routing: ImplementationRouting?,
        isLive: Bool
    ) -> Bool {
        guard anchor.hasPrefix("agents.") else { return false }
        switch anchor {
        case "agents.usage":
            try? AgentSettings.set(AgentSettings.Key.usage, value: nil, environment: environment)
        case "agents.workerModels":
            try? AgentSettings.set(AgentSettings.Key.model, value: nil, environment: environment)
            try? AgentSettings.set(AgentSettings.Key.workerEffort, value: nil, environment: environment)
        case "agents.concurrency":
            try? AgentSettings.set(AgentSettings.Key.maxConcurrent, value: nil, environment: environment)
        case "agents.tokens":
            try? AgentSettings.set(AgentSettings.Key.tokenBudget, value: nil, environment: environment)
        case "agents.advanced.allowed":
            try? AgentSettings.set(AgentSettings.Key.allowedModels, value: nil, environment: environment)
        case "agents.advanced.spill":
            let target = routing ?? (isLive ? ImplementationRouting.shared : nil)
            guard let target else { return false }
            if title == "Quota Spill workers" {
                target.models = ImplementationRouting.preferredWorkers
            } else if title == "Quota Spill reserve" {
                target.reserve = ImplementationRouting.defaultReserve
            } else {
                target.spillEnabled = false
            }
        case "agents.guiSandbox.access":
            if isLive {
                GUISandbox.shared.access = .ask
            } else {
                defaults.removeObject(forKey: GUISandbox.accessKey)
                defaults.removeObject(forKey: GUISandbox.legacyEnabledKey)
            }
        case "agents.guiSandbox.apps":
            if isLive {
                GUISandbox.shared.appRules = []
            } else {
                defaults.removeObject(forKey: GUISandbox.appRulesKey)
            }
        case "agents.guiSandbox.simulator":
            if isLive {
                GUISandbox.shared.allowSimulator = false
            } else {
                defaults.removeObject(forKey: GUISandbox.simulatorKey)
            }
        default:
            return false
        }
        return true
    }

    private static func resetSurroundings(
        _ anchor: String,
        defaults: UserDefaults,
        environment: [String: String],
        profileStore: ProfileStore?,
        isLive: Bool
    ) -> Bool {
        if anchor == "memory.saving" {
            let store = profileStore ?? (isLive ? ProfileStore.shared : nil)
            guard let store else { return false }
            for profile in store.profiles {
                if profile.memorySaving != .standard {
                    store.setMemorySaving(.standard, for: profile.id)
                }
                if !profile.isDefault && profile.ownMemory {
                    store.setOwnMemory(false, for: profile.id)
                }
            }
            return true
        }
        if anchor == "browser.app" {
            Preferences.set(BrowserChoice.key, value: nil, environment: environment)
            return true
        }
        if anchor.hasPrefix("extensions.") {
            let raw = String(anchor.dropFirst("extensions.".count))
            guard let item = AppExtension(rawValue: raw) else { return false }
            if isLive {
                ExtensionStore.shared.set(item, added: false)
            } else if item == .board {
                Preferences.set(TaskBoardVisibility.key, value: nil, environment: environment)
            } else {
                var added = ExtensionStore.decode(defaults.string(forKey: ExtensionStore.key) ?? "", board: false)
                added.remove(item)
                defaults.set(ExtensionStore.encode(added), forKey: ExtensionStore.key)
            }
            return true
        }
        if anchor.hasPrefix("languageServers.") {
            let id = String(anchor.dropFirst("languageServers.".count))
            guard LSPRegistry.builtIn.server(id: id) != nil else { return false }
            let updated = LSPOverrideEdits.reset(id: id, in: LSPConfigStore.loadOverrides(defaults: defaults))
            LSPConfigStore.saveOverrides(
                updated, defaults: defaults, notificationCenter: isLive ? .default : NotificationCenter())
            return true
        }
        return false
    }

    private static func resetNotifications(_ anchor: String, defaults: UserDefaults) -> Bool {
        guard anchor.hasPrefix("notifications.") else { return false }
        let legacy = defaults.string(forKey: "PCodeNotificationMode")
        switch anchor {
        case "notifications.questionPanel":
            defaults.removeObject(forKey: NotificationSettings.questionPanelKey)
        case "notifications.questionPosition":
            defaults.removeObject(forKey: NotificationSettings.questionsCenteredKey)
        case "notifications.inApp":
            defaults.removeObject(forKey: NotificationSettings.inAppKey)
        case "notifications.native":
            if legacy == "inAppOnly" {
                defaults.set(true, forKey: NotificationSettings.nativeKey)
            } else {
                defaults.removeObject(forKey: NotificationSettings.nativeKey)
            }
        case "notifications.backgroundOnly":
            if legacy == "always" {
                defaults.set(true, forKey: NotificationSettings.backgroundOnlyKey)
            } else {
                defaults.removeObject(forKey: NotificationSettings.backgroundOnlyKey)
            }
        case "notifications.sounds":
            defaults.removeObject(forKey: NotificationSettings.soundsKey)
        case "notifications.badge":
            defaults.removeObject(forKey: NotificationSettings.badgeKey)
        case "notifications.questions":
            defaults.removeObject(forKey: NotificationSettings.questionsKey)
        case "notifications.issues":
            defaults.removeObject(forKey: NotificationSettings.issuesKey)
        case "notifications.completions":
            defaults.removeObject(forKey: NotificationSettings.completionsKey)
        case "notifications.info":
            defaults.removeObject(forKey: NotificationSettings.infoKey)
        case "notifications.position":
            defaults.removeObject(forKey: NotificationSettings.positionKey)
        case "notifications.duration":
            defaults.removeObject(forKey: NotificationSettings.durationKey)
        case "notifications.previews":
            defaults.removeObject(forKey: NotificationSettings.previewsKey)
        case "notifications.groupBySession":
            defaults.removeObject(forKey: NotificationSettings.groupKey)
        default:
            return false
        }
        return true
    }

    // MARK: - Collecting

    private struct Builder {
        var found: [(anchor: String, title: String?, value: String, defaultValue: String)] = []

        mutating func add(_ anchor: String, _ value: String, default defaultValue: String, title: String? = nil) {
            guard value != defaultValue else { return }
            found.append((anchor, title, value, defaultValue))
        }

        mutating func add(_ anchor: String, _ value: Bool, default defaultValue: Bool) {
            add(anchor, value ? "On" : "Off", default: defaultValue ? "On" : "Off")
        }
    }

    private static func addGeneral(_ list: inout Builder, _ saved: Saved) {
        let defaults = saved.defaults
        list.add(
            "general.sandbox", SandboxState.fromPreferences(saved.preferences).defaultEnabled,
            default: SandboxState.fromPreferences([:]).defaultEnabled)
        list.add("general.menuBar", StatusMenu.isEnabled(in: defaults), default: StatusMenu.isEnabled(in: untouched))
        list.add(
            "general.doneAfter", SessionDone.title(quietDays: HistoryStore.savedDoneAfterDays(in: defaults)),
            default: SessionDone.title(quietDays: SessionDone.defaultQuietDays))
        list.add("general.doneWhenDelivered", defaults.bool(forKey: HistoryStore.doneWhenDeliveredKey), default: false)
        list.add("general.doneAfterReading", defaults.bool(forKey: HistoryStore.doneAfterReadingKey), default: false)

        let model = Conductor.loadModel(environment: saved.environment)
        list.add("general.conductorModel", model.isEmpty ? "Default session model" : model, default: "Default session model")
        list.add(
            "general.conductorEffort", effort(Conductor.loadEffort(environment: saved.environment)),
            default: effort("default"))
        let defaultProfileName = saved.profiles.first(where: { $0.id == Profile.defaultID })?.name ?? "Default"
        let conductorProfileID = Conductor.loadProfileID(environment: saved.environment)
        let conductorProfileName = saved.profiles.first(where: { $0.id == conductorProfileID })?.name
            ?? defaultProfileName
        list.add("general.conductorProfile", conductorProfileName, default: defaultProfileName)

        list.add(
            "general.modelAccess", ModelAccess.savedMode(defaults).label, default: ModelAccess.savedMode(untouched).label)
        list.add("general.keepAwake", KeepAwake.savedMode(defaults).label, default: KeepAwake.savedMode(untouched).label)
        list.add(
            "general.keepAwakeOnAC", KeepAwake.savedOnlyOnACPower(defaults),
            default: KeepAwake.savedOnlyOnACPower(untouched))
    }

    private static func addAppearance(_ list: inout Builder, _ saved: Saved) {
        // Any value will do for the font check: it only decides how text is drawn.
        let now = Typography(defaults: saved.defaults, codeFamilyAvailable: true)
        let base = Typography(defaults: untouched, codeFamilyAvailable: true)
        let effectiveAppearance = normalizedWindowAppearance(now.windowAppearance)
        let canvasMode: Typography.CanvasMode = switch effectiveAppearance {
        case nil, .system: .system
        case .light: .light
        case .dark: Typography.CanvasMode(now.darkCanvas)
        }
        list.add("appearance.windowAppearance", canvasMode.label, default: base.canvasMode.label)
        // System picks its dark canvas beside the dark colors.
        if canvasMode == .system {
            list.add(
                "appearance.darkColors", Typography.CanvasMode(now.darkCanvas).label,
                default: Typography.CanvasMode(base.darkCanvas).label, title: "Dark background")
        }
        list.add("appearance.lightColors", now.lightPalette.name, default: base.lightPalette.name)
        list.add("appearance.darkColors", now.darkPalette.name, default: base.darkPalette.name)
        list.add("appearance.matchesModel", now.matchesModel, default: base.matchesModel)
        list.add("appearance.proseColor", now.proseColor.label, default: base.proseColor.label)
        list.add("appearance.style", now.style.label, default: base.style.label)
        list.add(
            "appearance.codeFont", now.codeFamily ?? Typography.defaultCodeFamily, default: Typography.defaultCodeFamily)
        list.add(
            "appearance.proseFont", now.proseFamily ?? Typography.defaultProseFamily,
            default: Typography.defaultProseFamily)
        list.add("appearance.weight", now.weight.label, default: base.weight.label)
        list.add("appearance.size", "\(Int(now.size)) pt", default: "\(Int(base.size)) pt")
        list.add("appearance.lineWidth", "\(Int(now.proseWidth)) ch", default: "\(Int(base.proseWidth)) ch")
    }

    private static func addTranscript(_ list: inout Builder, _ saved: Saved) {
        let now = TranscriptPreferences(defaults: saved.defaults)
        let base = TranscriptPreferences(defaults: untouched)
        list.add("transcript.promptStyle", now.promptStyle.title, default: base.promptStyle.title)
        let spinner = ActivitySpinnerStyle.resolve(saved.defaults.string(forKey: ActivitySpinnerStyle.defaultsKey) ?? "")
        list.add("transcript.activitySpinner", spinner.label, default: ActivitySpinnerStyle.defaultStyle.label)
        list.add("transcript.groupTools", now.groupTools, default: base.groupTools)
        list.add("transcript.foldSummaryFade", now.foldSummaryFade, default: base.foldSummaryFade)
        list.add("transcript.demoteNotes", now.demoteNotes, default: base.demoteNotes)
        list.add("transcript.foldThoughts", now.foldThoughts, default: base.foldThoughts)
        list.add("transcript.foldFinishedWork", now.foldFinishedWork, default: base.foldFinishedWork)
        list.add("transcript.foldSections", now.foldSections, default: base.foldSections)
        for category in AutoExpand.allCases {
            list.add(
                SettingsSearch.Anchor.autoExpand(category), now.autoExpand.contains(category),
                default: base.autoExpand.contains(category))
        }
        let pace = StreamingPaceMode.loadDefaultFromPreferences(saved.preferences)
        list.add(
            "transcript.pace", pace.rawValue.capitalized,
            default: StreamingPaceMode.loadDefaultFromPreferences([:]).rawValue.capitalized)
        list.add("transcript.blurRise", now.revealBlurRise, default: base.revealBlurRise)
        list.add("transcript.accentTint", now.revealEdgeTint, default: base.revealEdgeTint)
        list.add("transcript.effectOnBlocks", now.revealEffectOnBlocks, default: base.revealEffectOnBlocks)
        // The sliders sit just under these rows, and each only shows while its effect is on.
        var tuning = base.revealParams
        if pace != .off, now.revealBlurRise || now.revealEdgeTint { tuning.featherWidth = now.revealParams.featherWidth }
        if pace != .off, now.revealBlurRise {
            tuning.blurRadius = now.revealParams.blurRadius
            tuning.rise = now.revealParams.rise
        }
        if pace != .off, now.revealEdgeTint { tuning.tintStrength = now.revealParams.tintStrength }
        if tuning != base.revealParams {
            list.add("transcript.effectOnBlocks", "Custom", default: "Standard", title: "Effect tuning")
        }
    }

    private static func addEditor(_ list: inout Builder, _ saved: Saved) {
        let now = ViSettings(preferences: saved.preferences)
        let base = ViSettings()
        func keys(_ settings: ViSettings) -> String { settings.enabled ? "Vi" : "Emacs" }
        func leader(_ settings: ViSettings) -> String {
            switch settings.leader {
            case nil: "Off"
            case " ": "Space"
            case let key?: key
            }
        }
        func escape(_ settings: ViSettings) -> String {
            settings.escapeSequence.map { "Escape or \($0)" } ?? "Escape"
        }
        list.add("editor.keyBindings", keys(now), default: keys(base))
        let style = saved.defaults.string(forKey: ComposerStyle.key).flatMap(ComposerStyle.init) ?? .classic
        list.add("editor.composerStyle", style.label, default: ComposerStyle.classic.label, title: "Composer style")
        let placement = saved.defaults.string(forKey: ModelPlacement.key).flatMap(ModelPlacement.init) ?? .aboveEditor
        list.add("editor.modelPlacement", placement.label, default: ModelPlacement.aboveEditor.label)
        list.add("editor.leader", leader(now), default: leader(base))
        list.add("editor.escape", escape(now), default: escape(base))
        list.add("editor.wrappedRows", now.wrappedRows, default: base.wrappedRows)
    }

    private static func addSpeech(_ list: inout Builder, _ saved: Saved) {
        let now = SpeechPreferences(defaults: saved.defaults)
        let base = SpeechPreferences(defaults: untouched)
        list.add("speech.enabled", now.enabled, default: base.enabled)
        list.add("speech.provider", now.provider.title, default: base.provider.title)
        list.add("speech.livePreview", now.livePreview, default: base.livePreview)
        list.add(
            "speech.maxMinutes", SpeechLimit.label(now.maxMinutes), default: SpeechLimit.label(base.maxMinutes))
        list.add("speech.cleanup", now.cleanup, default: base.cleanup)
        list.add("speech.waveformStyle", now.waveformStyle.title, default: base.waveformStyle.title)
        list.add("speech.builtInTerms", now.useBuiltInTerms, default: base.useBuiltInTerms)
        list.add("speech.keepDictations", now.keepDictations, default: base.keepDictations)

        let hold = DictationHoldKeyPreferences(defaults: saved.defaults)
        let baseHold = DictationHoldKeyPreferences(defaults: untouched)
        // One trigger for both sides: changing Quick Keys' own is listed under Shortcuts.
        let trigger = QuickKeysStore(defaults: saved.defaults).trigger
        list.add("speech.holdKey", hold.holdKey.label(trigger: trigger), default: baseHold.holdKey.label(trigger: trigger))
        list.add("speech.holdKeyEverywhere", hold.everywhere, default: baseHold.everywhere)
    }

    private static func addShortcuts(_ list: inout Builder, _ saved: Saved) {
        typealias Anchor = SettingsSearch.Anchor
        let none = "None"
        let hotkeys = GlobalHotkeys.load(from: saved.defaults)
        for action in GlobalAction.allCases {
            list.add(
                Anchor.globalShortcut(action), hotkeys[action]?.shortcut.label ?? none,
                default: action.defaultHotkey?.shortcut.label ?? none)
        }
        for (action, shortcut) in ShortcutStore.load(from: saved.defaults) {
            list.add(Anchor.shortcut(action), shortcut?.label ?? none, default: action.defaultShortcut.label)
        }
        let quick = QuickKeysStore(defaults: saved.defaults)
        let base = QuickKeysStore(defaults: untouched)
        func delay(_ store: QuickKeysStore) -> String {
            store.delay == 0 ? "At once" : "After \(store.delay.formatted()) s"
        }
        list.add(Anchor.quickKeys("trigger"), quick.trigger.title, default: base.trigger.title)
        list.add(Anchor.quickKeys("delay"), delay(quick), default: delay(base))
        list.add(Anchor.quickKeys("hints"), quick.showsHints, default: base.showsHints)
        let rebound = quick.map.overrides.count
        list.add(Anchor.quickKeys("bindings"), rebound == 0 ? "Standard" : "\(rebound) changed", default: "Standard")
    }

    private static func addAgents(_ list: inout Builder, _ saved: Saved) {
        let now = AgentSettings.load(environment: saved.environment)
        let base = AgentSettings()
        func workers(_ settings: AgentSettings) -> String {
            let model = settings.model.fixedSpec ?? "Same as lead"
            let takesEffort = settings.model.fixedSpec.map(AgentSettings.takesWorkerEffort) ?? true
            return settings.workerEffort == "default" || !takesEffort ? model : "\(model), \(effort(settings.workerEffort)) effort"
        }
        func concurrency(_ settings: AgentSettings) -> String {
            settings.maxConcurrent == 0 ? "Unlimited" : "\(settings.maxConcurrent)"
        }
        func allowed(_ settings: AgentSettings) -> String {
            settings.allowedModels.isEmpty ? "Unrestricted" : "\(settings.allowedModels.count) allowed"
        }
        list.add("agents.usage", now.usage.label, default: base.usage.label)
        list.add("agents.workerModels", workers(now), default: workers(base))
        list.add("agents.concurrency", concurrency(now), default: concurrency(base))
        list.add(
            "agents.tokens", AgentSettings.displayTokenBudget(now.tokenBudget),
            default: AgentSettings.displayTokenBudget(base.tokenBudget))
        let spill = QuotaSpill()
        list.add("agents.advanced.spill", saved.spill.enabled, default: spill.enabled)
        list.add(
            "agents.advanced.spill", saved.spill.models.isEmpty ? "None" : saved.spill.models.joined(separator: ", "),
            default: spill.models.joined(separator: ", "), title: "Quota Spill workers")
        list.add(
            "agents.advanced.spill", "\(saved.spill.reserve)%", default: "\(spill.reserve)%", title: "Quota Spill reserve")
        list.add("agents.advanced.allowed", allowed(now), default: allowed(base))
        list.add(
            "agents.guiSandbox.access", GUISandbox.savedAccess(saved.defaults).label,
            default: GUISandbox.savedAccess(untouched).label)
        let apps = GUISandbox.savedAppRules(saved.defaults).map { "\($0.name): \($0.choice.label)" }
        list.add("agents.guiSandbox.apps", apps.isEmpty ? "None" : apps.joined(separator: ", "), default: "None")
        list.add("agents.guiSandbox.simulator", saved.defaults.bool(forKey: GUISandbox.simulatorKey), default: false)
    }

    /// Memory, Browser, Extensions and Language Servers.
    private static func addSurroundings(_ list: inout Builder, _ saved: Saved) {
        let preferences = saved.preferences
        let memory = saved.profiles.compactMap { profile -> String? in
            let parts = [
                profile.memorySaving == .standard ? nil : profile.memorySaving.label,
                profile.ownMemory ? "Its own global memory" : nil,
            ].compactMap { $0 }
            guard !parts.isEmpty else { return nil }
            let text = parts.joined(separator: ", ")
            return saved.profiles.count > 1 ? "\(profile.name): \(text)" : text
        }
        let standard = MemorySaving.standard.label
        list.add("memory.saving", memory.isEmpty ? standard : memory.joined(separator: "; "), default: standard)

        list.add(
            "browser.app", BrowserChoice(path: preferences[BrowserChoice.key] as? String).title,
            default: BrowserChoice.automatic.title)

        let added = ExtensionStore.decode(
            saved.defaults.string(forKey: ExtensionStore.key) ?? "",
            board: TaskBoardVisibility.enabled(preferences: preferences))
        for item in AppExtension.allCases {
            list.add(item.settingsAnchor, added.contains(item) ? "Added" : "Not added", default: "Not added")
        }

        for override in LSPConfigStore.loadOverrides(defaults: saved.defaults) {
            guard let server = LSPRegistry.builtIn.server(id: override.id) else { continue }
            let standard = server.isEnabled ? "Automatic" : "Off"
            let enabled = override.isEnabled ?? server.isEnabled
            list.add(
                SettingsSearch.Anchor.languageServer(server.id),
                enabled ? override.command?.commandLine ?? "Automatic" : "Off", default: standard)
        }
    }

    private static func addNotifications(_ list: inout Builder, _ saved: Saved) {
        let now = NotificationSettings(defaults: saved.defaults)
        let base = NotificationSettings(defaults: untouched)
        func seconds(_ defaults: UserDefaults) -> String {
            let seconds = defaults.integer(forKey: NotificationSettings.durationKey)
            return seconds > 0 ? "\(seconds) seconds" : "Automatic"
        }
        func corner(_ defaults: UserDefaults) -> String {
            defaults.bool(forKey: NotificationSettings.questionsCenteredKey) ? "Top center" : "Top right"
        }
        list.add("notifications.questionPanel", now.questionPanel, default: base.questionPanel)
        list.add("notifications.questionPosition", corner(saved.defaults), default: corner(untouched))
        list.add("notifications.inApp", now.inApp, default: base.inApp)
        list.add("notifications.native", now.native, default: base.native)
        list.add("notifications.backgroundOnly", now.backgroundOnly, default: base.backgroundOnly)
        list.add("notifications.sounds", now.sounds, default: base.sounds)
        list.add("notifications.badge", now.badge, default: base.badge)
        list.add("notifications.questions", now.allows("question"), default: base.allows("question"))
        list.add("notifications.issues", now.allows("failed"), default: base.allows("failed"))
        list.add("notifications.completions", now.allows("completed"), default: base.allows("completed"))
        list.add("notifications.info", now.allows("info"), default: base.allows("info"))
        list.add("notifications.position", now.position.label, default: base.position.label)
        list.add("notifications.duration", seconds(saved.defaults), default: seconds(untouched))
        list.add(
            "notifications.previews", now.previews ? "Use system setting" : "Hidden",
            default: base.previews ? "Use system setting" : "Hidden")
        list.add("notifications.groupBySession", now.groupBySession, default: base.groupBySession)
    }

    private static func effort(_ level: String) -> String { level == "xhigh" ? "XHigh" : level.capitalized }
}

extension SettingsChanges.QuotaSpill {
    @MainActor
    init(_ routing: ImplementationRouting) {
        enabled = routing.spillEnabled
        reserve = routing.reserve
        // An unreadable file empties the pool; the user didn't.
        if routing.saveError == nil { models = routing.models }
    }
}

// MARK: - Sidebar

/// The Settings sidebar's Changed filter: every setting not at its default, by pane, with what
/// it was and what it is. Picking one opens its row and leaves the list up, to step through them.
struct SettingsChangeList: View {
    let changes: [SettingsChange]
    /// Whether a search is narrowing the list, for the empty text.
    let isSearching: Bool
    @Binding var selection: String?
    var onReset: ((SettingsChange) -> Void)? = nil

    var body: some View {
        List(selection: $selection) {
            if changes.isEmpty {
                Text(isSearching ? "No Results" : "Everything is at its default")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .selectionDisabled()
            }
            ForEach(SettingsPane.groups.flatMap { $0 }) { pane in
                let rows = changes.filter { $0.entry.pane == pane }
                if !rows.isEmpty {
                    Section(pane.title) {
                        ForEach(rows) { change in
                            SettingsChangeRow(
                                change: change,
                                onReset: onReset.map { reset in { reset(change) } }
                            )
                            .tag(change.id)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Settings changed from their defaults")
    }
}

private struct SettingsChangeRow: View {
    let change: SettingsChange
    let onReset: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(change.title).lineLimit(1)
                Text("\(change.defaultValue) → \(change.value)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help("\(change.title): \(change.value). Default: \(change.defaultValue).")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(change.title), \(change.value), default \(change.defaultValue)")

            if let onReset {
                Button(action: onReset) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Reset \(change.title)")
                .accessibilityLabel("Reset \(change.title)")
            }
        }
        .padding(.vertical, 1)
    }
}
