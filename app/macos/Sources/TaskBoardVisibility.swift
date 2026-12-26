import AppKit
import Combine

/// The `task_board` preference (off until the Board extension is added: `ExtensionStore`, or
/// `pcode config set task_board on`). Off hides the board's entry points (title-bar button,
/// menu items, `⌥⌘B`/`⇧⌘T`, the sidebar Backlog section, `/todo`); the feature code itself
/// stays unfenced. The retired `experimental` key that used to gate it is ignored.
@MainActor
final class TaskBoardVisibility: ObservableObject {
    static let shared = TaskBoardVisibility()
    nonisolated static let key = "task_board"

    @Published private(set) var enabled: Bool

    private var activeObserver: NSObjectProtocol?

    private init() {
        enabled = Self.enabled(preferences: Preferences.load())
        // Pick up `pcode config set task_board …` made while the app was in the background.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { TaskBoardVisibility.shared.reload() }
        }
    }

    nonisolated static func enabled(preferences: [String: Any]) -> Bool {
        (preferences[key] as? String) == "on"
    }

    func reload() {
        let value = Self.enabled(preferences: Preferences.load())
        if value != enabled { enabled = value }
    }

    func set(_ on: Bool) {
        Preferences.set(Self.key, value: on ? "on" : "off")
        enabled = on
    }
}
