import SwiftUI

enum ModelPlacement: String {
    case aboveEditor, titleBar
    static let key = "PCodeModelPlacement"

    var label: String {
        switch self {
        case .aboveEditor: "With editor"
        case .titleBar: "Title bar"
        }
    }

    func showsAboveEditor(hasTitleControls: Bool) -> Bool {
        self == .aboveEditor || !hasTitleControls
    }

    /// Side goes with the model: above the editor, unless that row only comes and goes.
    func showsSideInTitleBar(hasTitleControls: Bool) -> Bool { !showsAboveEditor(hasTitleControls: hasTitleControls) }
}

enum ComposerCompaction {
    static func providerLabel(_ id: String) -> String {
        let pair = id.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let aliases = ["openai-codex": "Codex", "openai": "OpenAI", "claude": "Claude",
                       "anthropic": "Anthropic", "google": "Google", "google-cloud": "Vertex",
                       "bedrock": "Bedrock", "antigravity": "AGY", "grok": "Grok"]
        guard let first = pair.first, let alias = aliases[String(first)] else { return id }
        return alias + id.dropFirst(first.count)
    }

    static func effortName(_ effort: String) -> String {
        switch effort.lowercased() {
        case "default": "Default"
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
        case "default": "Default"
        case "persistent": "∞"
        default: effort
        }
    }
}
