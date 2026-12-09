import AppKit
import Combine

/// The `task_board` preference (on by default; `pcode config set task_board off` or
/// Settings > General > Task Board). Off hides the board's entry points (title-bar button,
/// menu items, `⌥⌘B`/`⇧⌘T`, the sidebar Backlog section, `/todo`); the feature code itself
/// stays unfenced. The retired `experimental` key that used to gate it is ignored.
@MainActor
final class PCodeTaskBoardVisibility: ObservableObject {
    static let shared = PCodeTaskBoardVisibility()
    nonisolated static let key = "task_board"

    @Published private(set) var enabled: Bool

    private var activeObserver: NSObjectProtocol?

    private init() {
        enabled = Self.enabled(preferences: PCodePreferences.load())
        // Pick up `pcode config set task_board …` made while the app was in the background.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { PCodeTaskBoardVisibility.shared.reload() }
        }
    }

    nonisolated static func enabled(preferences: [String: Any]) -> Bool {
        (preferences[key] as? String) != "off"
    }

    func reload() {
        let value = Self.enabled(preferences: PCodePreferences.load())
        if value != enabled { enabled = value }
    }

    func set(_ on: Bool) {
        PCodePreferences.set(Self.key, value: on ? "on" : "off")
        enabled = on
    }
}
