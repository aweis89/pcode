import AppKit
import SwiftUI
import UserNotifications

/// Read a fresh snapshot when deciding how to deliver each event.
struct NotificationSettings: Sendable {
    enum Position: String, CaseIterable, Sendable {
        case topRight, topLeft, bottomRight, bottomLeft

        var label: String {
            switch self {
            case .topRight: "Top right"
            case .topLeft: "Top left"
            case .bottomRight: "Bottom right"
            case .bottomLeft: "Bottom left"
            }
        }
    }

    static let inAppKey = "PCodeNotificationInApp"
    static let nativeKey = "PCodeNotificationNative"
    static let questionPanelKey = "PCodeNotificationQuestionPanel"
    static let questionsCenteredKey = "PCodeNotificationQuestionsCentered"
    static let backgroundOnlyKey = "PCodeNotificationBackgroundOnly"
    static let soundsKey = "PCodeNotificationSounds"
    static let badgeKey = "PCodeNotificationBadge"
    static let previewsKey = "PCodeNotificationPreviews"
    static let groupKey = "PCodeNotificationGroupBySession"
    static let questionsKey = "PCodeNotificationQuestions"
    static let issuesKey = "PCodeNotificationIssues"
    static let completionsKey = "PCodeNotificationCompletions"
    static let infoKey = "PCodeNotificationInfo"
    static let positionKey = "PCodeNotificationPosition"
    static let durationKey = "PCodeNotificationDuration"

    let inApp: Bool
    let native: Bool
    let questionPanel: Bool
    let backgroundOnly: Bool
    let sounds: Bool
    let badge: Bool
    let previews: Bool
    let groupBySession: Bool
    let position: Position
    private let questions: Bool
    private let issues: Bool
    private let completions: Bool
    private let info: Bool
    private let seconds: Int

    init(defaults: UserDefaults = .standard) {
        func enabled(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        // Use the old delivery selection until the corresponding toggle is set.
        let legacy = defaults.string(forKey: "PCodeNotificationMode")
        inApp = enabled(Self.inAppKey)
        native = defaults.object(forKey: Self.nativeKey) as? Bool ?? (legacy != "inAppOnly")
        questionPanel = enabled(Self.questionPanelKey)
        backgroundOnly = defaults.object(forKey: Self.backgroundOnlyKey) as? Bool ?? (legacy != "always")
        sounds = enabled(Self.soundsKey)
        badge = enabled(Self.badgeKey)
        previews = enabled(Self.previewsKey)
        groupBySession = enabled(Self.groupKey)
        questions = enabled(Self.questionsKey)
        issues = enabled(Self.issuesKey)
        completions = enabled(Self.completionsKey)
        info = defaults.bool(forKey: Self.infoKey)
        position = Position(rawValue: defaults.string(forKey: Self.positionKey) ?? "") ?? .topRight
        seconds = defaults.integer(forKey: Self.durationKey)
    }

    func allows(_ kind: String) -> Bool {
        switch kind {
        case "question", "approval", SessionAttention.handover: questions
        case "blocked", "failed", "incomplete": issues
        case "completed": completions
        case "info": info
        default: false
        }
    }

    func duration(for kind: String) -> TimeInterval {
        if seconds > 0 { return TimeInterval(seconds) }
        return kind == "info" || kind == "completed" ? 5 : 15
    }

    static func isAtDefaults(in defaults: UserDefaults = .standard) -> Bool {
        let current = NotificationSettings(defaults: defaults)
        return current.inApp
            && current.native
            && current.questionPanel
            && !defaults.bool(forKey: questionsCenteredKey)
            && current.backgroundOnly
            && current.sounds
            && current.badge
            && current.previews
            && current.groupBySession
            && current.allows("question")
            && current.allows("failed")
            && current.allows("completed")
            && !current.allows("info")
            && current.position == .topRight
            && defaults.integer(forKey: durationKey) == 0
    }

    /// Migrates the legacy `PCodeNotificationMode` key into explicit `nativeKey`/`backgroundOnlyKey`
    /// booleans once so `@AppStorage` toggles can always use constant `true` defaults and Reset works.
    static func migrateLegacyMode(in defaults: UserDefaults = .standard) {
        guard let legacy = defaults.string(forKey: "PCodeNotificationMode") else { return }
        if defaults.object(forKey: nativeKey) == nil {
            defaults.set(legacy != "inAppOnly", forKey: nativeKey)
        }
        if defaults.object(forKey: backgroundOnlyKey) == nil {
            defaults.set(legacy != "always", forKey: backgroundOnlyKey)
        }
        defaults.removeObject(forKey: "PCodeNotificationMode")
    }

    static func resetDefaults(in defaults: UserDefaults = .standard) {
        for key in [
            inAppKey, nativeKey, questionPanelKey, questionsCenteredKey, backgroundOnlyKey,
            soundsKey, badgeKey, previewsKey, groupKey, questionsKey, issuesKey,
            completionsKey, infoKey, positionKey, durationKey, "PCodeNotificationMode",
        ] {
            defaults.removeObject(forKey: key)
        }
    }

    static func questionPanelDisabledReason(questions: Bool) -> String? {
        questions ? nil : "Requires \"Questions and approvals\" below."
    }

    static func questionPositionDisabledReason(questions: Bool, questionPanel: Bool) -> String? {
        if !questions { return "Requires \"Questions and approvals\" below." }
        return questionPanel ? nil : "Requires \"Show questions over any app\" above."
    }

    static func backgroundOnlyDisabledReason(native: Bool) -> String? {
        native ? nil : "Requires \"Send macOS notifications\" above."
    }

    static func inAppSectionDisabledReason(inApp: Bool) -> String? {
        inApp ? nil : "Turn on \"Show in-app notifications\" above to customize in-app banners."
    }

    static func nativeSectionDisabledReason(native: Bool) -> String? {
        native ? nil : "Turn on \"Send macOS notifications\" above to configure macOS alerts."
    }

    @MainActor static func openPane() {
        SettingsController.shared.show(tab: NotificationSettingsPane.tab)
    }
}

struct NotificationSettingsPane: View {
    static let tab = "notifications"
    private typealias Settings = NotificationSettings

    @AppStorage(Settings.inAppKey) private var inApp = true
    @AppStorage(Settings.nativeKey) private var native = true
    @AppStorage(Settings.questionPanelKey) private var questionPanel = true
    @AppStorage(Settings.questionsCenteredKey) private var questionsCentered = false
    @AppStorage(Settings.backgroundOnlyKey) private var backgroundOnly = true

    init() {
        Settings.migrateLegacyMode()
    }
    @AppStorage(Settings.soundsKey) private var sounds = true
    @AppStorage(Settings.badgeKey) private var badge = true
    @AppStorage(Settings.previewsKey) private var previews = true
    @AppStorage(Settings.groupKey) private var groupBySession = true
    @AppStorage(Settings.questionsKey) private var questions = true
    @AppStorage(Settings.issuesKey) private var issues = true
    @AppStorage(Settings.completionsKey) private var completions = true
    @AppStorage(Settings.infoKey) private var info = false
    @AppStorage(Settings.positionKey) private var position = Settings.Position.topRight
    @AppStorage(Settings.durationKey) private var seconds = 0
    @State private var permission = "Checking…"
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Form {
            Section {
                SettingsToggleRow(
                    title: "Show questions over any app",
                    isOn: $questionPanel,
                    disabled: !questions,
                    detail: Settings.questionPanelDisabledReason(questions: questions)
                )
                .settingsAnchor("notifications.questionPanel")
                let positionDisabled = !questions || !questionPanel
                LabeledContent {
                    Picker("Position", selection: $questionsCentered) {
                        Text("Top right").tag(false)
                        Text("Top center").tag(true)
                    }
                    .labelsHidden()
                    .disabled(positionDisabled)
                    .opacity(positionDisabled ? SettingsToggleDimming.disabledOpacity : 1)
                } label: {
                    SettingLabel(
                        "Position",
                        detail: Settings.questionPositionDisabledReason(
                            questions: questions, questionPanel: questionPanel),
                        dimmedTitle: positionDisabled)
                }
                .padding(.leading, 18)
                .settingsAnchor("notifications.questionPosition")
            } footer: {
                Text("A question from any session drops down as a short preview at the top of the screen. Point at it to answer without opening Pcode. Turn this off to get cards and macOS alerts instead.")
                    .settingsFooter()
            }
            Section {
                Toggle("Show in-app notifications", isOn: $inApp)
                    .settingsAnchor("notifications.inApp")
                Toggle("Send macOS notifications", isOn: $native)
                    .settingsAnchor("notifications.native")
                SettingsToggleRow(
                    title: "Only when Pcode is in the background",
                    isOn: $backgroundOnly,
                    disabled: !native,
                    detail: Settings.backgroundOnlyDisabledReason(native: native)
                )
                .padding(.leading, 18)
                .settingsAnchor("notifications.backgroundOnly")
                Toggle("Play sounds", isOn: $sounds)
                    .settingsAnchor("notifications.sounds")
                Toggle("Show Dock badge", isOn: $badge)
                    .settingsAnchor("notifications.badge")
            } footer: {
                if native && backgroundOnly && inApp {
                    Text("After a minute away, macOS reminds you once about unread requests that still need you.")
                        .settingsFooter()
                } else if native && !backgroundOnly && inApp {
                    Text("Both Pcode and macOS show alerts while you’re working in Pcode.")
                        .settingsFooter()
                } else {
                    Text("You can always review recent notifications from the bell in the title bar.")
                        .settingsFooter()
                }
            }
            Section("Notify me about") {
                Toggle("Questions and approvals", isOn: $questions)
                    .settingsAnchor("notifications.questions")
                Toggle("Blocked, failed or incomplete turns", isOn: $issues)
                    .settingsAnchor("notifications.issues")
                Toggle("Completions", isOn: $completions)
                    .settingsAnchor("notifications.completions")
                Toggle("Informational updates", isOn: $info)
                    .settingsAnchor("notifications.info")
            }
            Section {
                Picker("Position", selection: $position) {
                    ForEach(Settings.Position.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .disabled(!inApp)
                .opacity(inApp ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("notifications.position")
                Picker("Duration", selection: $seconds) {
                    Text("Automatic (5 or 15 seconds)").tag(0)
                    ForEach([5, 10, 15, 30], id: \.self) { value in
                        Text("\(value) seconds").tag(value)
                    }
                }
                .disabled(!inApp)
                .opacity(inApp ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("notifications.duration")
            } header: {
                Text("In-app banners")
            } footer: {
                if let reason = Settings.inAppSectionDisabledReason(inApp: inApp) {
                    Text(reason).settingsFooter()
                }
            }
            Section {
                Picker("Previews", selection: $previews) {
                    Text("Use system setting").tag(true)
                    Text("Hidden").tag(false)
                }
                .disabled(!native)
                .opacity(native ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("notifications.previews")
                Toggle("Group by session", isOn: $groupBySession)
                    .disabled(!native)
                    .settingsAnchor("notifications.groupBySession")
                LabeledContent("Permission", value: permission)
                    .disabled(!native)
                    .opacity(native ? 1 : SettingsToggleDimming.disabledOpacity)
                    .settingsAnchor("notifications.permission")
                HStack {
                    Button("Open Notification Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                    Spacer()
                    Button("Send Test Alert") { Task { await sendTest() } }
                        .disabled(testing)
                }
                .disabled(!native)
                .opacity(native ? 1 : SettingsToggleDimming.disabledOpacity)
                if let testResult {
                    Text(testResult)
                        .foregroundStyle(.secondary)
                        .opacity(native ? 1 : SettingsToggleDimming.disabledOpacity)
                }
            } header: {
                Text("macOS notifications")
            } footer: {
                if let reason = Settings.nativeSectionDisabledReason(native: native) {
                    Text(reason).settingsFooter()
                }
            }
            Section {
                SettingsResetRow(
                    title: "Reset notification settings",
                    detail: "Return delivery, banner, and alert preferences to their defaults.",
                    disabled: isAtDefaults,
                    action: resetDefaults
                )
            }
        }
        .formStyle(.grouped)
        .task { await refreshPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermission() }
        }
    }

    private var isAtDefaults: Bool {
        inApp && native && questionPanel && !questionsCentered && backgroundOnly
            && sounds && badge && previews && groupBySession
            && questions && issues && completions && !info
            && position == .topRight && seconds == 0
    }

    private func resetDefaults() {
        inApp = true
        native = true
        questionPanel = true
        questionsCentered = false
        backgroundOnly = true
        sounds = true
        badge = true
        previews = true
        groupBySession = true
        questions = true
        issues = true
        completions = true
        info = false
        position = .topRight
        seconds = 0
        Settings.resetDefaults()
    }

    private func refreshPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        permission = switch settings.authorizationStatus {
        case .notDetermined: "Not requested"
        case .denied: "Denied"
        case .authorized: settings.alertSetting == .enabled ? "Allowed" : "Allowed (alerts off)"
        case .provisional: "Quiet delivery"
        @unknown default: "Unknown"
        }
    }

    private func sendTest() async {
        testing = true
        defer { testing = false }
        let center = UNUserNotificationCenter.current()
        do {
            if try await center.requestAuthorization(options: [.alert, .sound, .badge]) {
                let content = UNMutableNotificationContent()
                content.title = "Pcode"
                content.body = "This is a test notification."
                content.userInfo = ["pcode_test": true]
                if sounds { content.sound = .default }
                try await center.add(UNNotificationRequest(identifier: "pcode-test", content: content, trigger: nil))
                testResult = "Test sent. Focus and macOS alert settings may silence it."
            } else {
                testResult = "Allow notifications in System Settings to receive a test alert."
            }
        } catch {
            testResult = error.localizedDescription
        }
        await refreshPermission()
    }
}
