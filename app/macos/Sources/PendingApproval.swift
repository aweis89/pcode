import Foundation

/// MCP distinguishes an explicit decline from dismissal. Ordinary approvals deny both.
struct PendingApproval: Identifiable {
    enum Choice: String { case accept, always, alternative, decline, cancel }

    var mcpServer: String? = nil
    var mcpToken: String? = nil
    let id = UUID()
    let title: String
    /// Prose: why the agent is asking.
    let message: String
    /// A short secondary note under everything else.
    let detail: String
    let allowLabel: String
    let denyLabel: String
    /// Adds a button that allows it from now on, not just this time.
    var alwaysLabel: String? = nil
    /// Adds a button for a second thing to allow in place of the first, not as well.
    var alternativeLabel: String? = nil
    /// Text to show verbatim in monospace (the command that runs on Allow), or empty.
    var code: String = ""
    /// A `SettingsSearch` entry id; adds a "Change in Settings…" link that opens it.
    var settingsEntry: String? = nil
    let resolve: (Choice) -> Void
}
