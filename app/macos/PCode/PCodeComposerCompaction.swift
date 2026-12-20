import SwiftUI

enum PCodeModelPlacement: String {
    case aboveEditor, titleBar
    static let key = "PCodeModelPlacement"

    func showsAboveEditor(hasTitleControls: Bool) -> Bool {
        self == .aboveEditor || !hasTitleControls
    }
}

enum PCodeComposerCompaction {
    static func providerLabel(_ id: String) -> String {
        let pair = id.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let aliases = ["openai-codex": "Codex", "openai": "OpenAI", "claude": "Claude",
                       "anthropic": "Anthropic", "google": "Google", "google-cloud": "Vertex",
                       "bedrock": "Bedrock", "antigravity": "AGY"]
        guard let first = pair.first, let alias = aliases[String(first)] else { return id }
        return alias + id.dropFirst(first.count)
    }

    static func effortName(_ effort: String) -> String {
        switch effort.lowercased() {
        case "default": "Auto"
        case "xhigh": "Extra high"
        case "low", "medium", "high", "persistent": effort.capitalized
        default: effort
        }
    }

    static func effortBadge(_ effort: String) -> String {
        switch effort.lowercased() {
        case "low": "L"
        case "medium": "M"
        case "high": "H"
        case "xhigh": "XH"
        case "default": "Auto"
        case "persistent": "∞"
        default: effort
        }
    }

    /// What the empty editor says while a turn runs: what Enter will do with the message,
    /// which the toolbar's send mode pill no longer spells out for the default mode.
    static func placeholder(busy: Bool, sendMode: String) -> String {
        guard busy else { return PCodeComposerEditorView.placeholder }
        switch sendMode {
        case "queue": return "Queue a message for after this reply…"
        case "interrupt": return "Interrupt with a new message…"
        default: return "Steer the reply…"
        }
    }

    /// The Send button's tooltip with a draft: what Enter does right now.
    static func sendHelp(busy: Bool, sendMode: String) -> String {
        guard busy else { return "Send (Enter)" }
        switch sendMode {
        case "queue": return "Queue for after this reply (Enter) · Ctrl+S changes the mode"
        case "interrupt": return "Interrupt and send (Enter) · Ctrl+S changes the mode"
        default: return "Steer the reply (Enter) · Ctrl+S changes the mode"
        }
    }
}
