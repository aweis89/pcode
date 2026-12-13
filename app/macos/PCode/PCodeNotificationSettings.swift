import AppKit
import SwiftUI
import UserNotifications

/// Read a fresh snapshot when deciding how to deliver each event.
struct PCodeNotificationSettings: Sendable {
    enum Mode: String, Sendable { case smart, always, inAppOnly }
    enum Position: String, Sendable { case topRight, topLeft, bottomRight, bottomLeft }

    static let modeKey = "PCodeNotificationMode"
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

    let mode: Mode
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
        mode = Mode(rawValue: defaults.string(forKey: Self.modeKey) ?? "") ?? .smart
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
        case "question", "approval": questions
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

    @MainActor static func openPane() {
        PCodeSettingsController.shared.show(tab: PCodeNotificationSettingsPane.tab)
    }
}

struct PCodeNotificationSettingsPane: View {
    static let tab = "notifications"
    private typealias Settings = PCodeNotificationSettings

    @AppStorage(Settings.modeKey) private var mode = Settings.Mode.smart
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
                Picker("Delivery", selection: $mode) {
                    Text("Smart").tag(Settings.Mode.smart)
                    Text("Always mirror").tag(Settings.Mode.always)
                    Text("In-app only").tag(Settings.Mode.inAppOnly)
                }
                .pickerStyle(.segmented)
                Toggle("Play sounds", isOn: $sounds)
                Toggle("Show Dock badge", isOn: $badge)
            } footer: {
                switch mode {
                case .smart: Text("Use in-app banners while working in Pcode and macOS alerts when away.")
                case .always: Text("Send macOS alerts even while working in Pcode.")
                case .inAppOnly: Text("Show banners in Pcode without sending macOS alerts.")
                }
            }
            Section("Notify me about") {
                Toggle("Questions and approvals", isOn: $questions)
                Toggle("Blocked, failed or incomplete turns", isOn: $issues)
                Toggle("Completions", isOn: $completions)
                Toggle("Informational updates", isOn: $info)
            }
            Section("In-app banners") {
                Picker("Position", selection: $position) {
                    Text("Top right").tag(Settings.Position.topRight)
                    Text("Top left").tag(Settings.Position.topLeft)
                    Text("Bottom right").tag(Settings.Position.bottomRight)
                    Text("Bottom left").tag(Settings.Position.bottomLeft)
                }
                Picker("Duration", selection: $seconds) {
                    Text("Automatic (5 or 15 seconds)").tag(0)
                    ForEach([5, 10, 15, 30], id: \.self) { value in
                        Text("\(value) seconds").tag(value)
                    }
                }
            }
            Section("macOS notifications") {
                Picker("Previews", selection: $previews) {
                    Text("Use system setting").tag(true)
                    Text("Hidden").tag(false)
                }
                Toggle("Group by session", isOn: $groupBySession)
                LabeledContent("Permission", value: permission)
                HStack {
                    Button("Open Notification Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                    Spacer()
                    Button("Send Test Alert") { Task { await sendTest() } }
                        .disabled(testing)
                }
                if let testResult { Text(testResult).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 500)
        .task { await refreshPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermission() }
        }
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
