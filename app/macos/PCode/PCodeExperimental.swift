import AppKit
import Combine

/// The `experimental` preference (off by default; `pcode config set experimental on` or
/// Settings > General). Unfinished Pcode.app features hide their entry points (toolbar
/// buttons, menu items, shortcuts) behind it; the feature code itself stays unfenced.
///
/// Currently gated: the Task Board and its sidebar Backlog section.
@MainActor
final class PCodeExperimental: ObservableObject {
    static let shared = PCodeExperimental()
    nonisolated static let key = "experimental"

    @Published private(set) var enabled: Bool

    private var activeObserver: NSObjectProtocol?

    private init() {
        enabled = Self.enabled(preferences: PCodePreferences.load())
        // Pick up `pcode config set experimental …` made while the app was in the background.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { PCodeExperimental.shared.reload() }
        }
    }

    nonisolated static func enabled(preferences: [String: Any]) -> Bool {
        (preferences[key] as? String) == "on"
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
