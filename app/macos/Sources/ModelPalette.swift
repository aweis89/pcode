import Foundation

/// The palette that suits a model's maker, for "Match model" (Settings › Appearance).
extension AppPalette {
    /// Nil for a model without a match, which keeps the palette picked in Settings.
    static func matching(model spec: String) -> AppPalette? {
        let parts = SessionMetadataDisplay.splitModel(spec.lowercased())
        // By name first: one gateway serves many makers' models. Only how it starts, after any
        // `vendor/` or `vendor.`: `qwen3-claude-distill` is a Qwen.
        let start = parts.name.split(separator: "/").last?.prefix { $0 != "-" }.split(separator: ".").last ?? ""
        if let family = families.first(where: { $0.prefixes.contains { start.hasPrefix($0) } }) {
            return family.palette
        }
        // Then a provider that serves only its maker's, for names like `opus` or `o3`.
        switch parts.provider?.prefix(while: { $0 != "@" }) {
        case "claude", "anthropic": return .ember
        case "openai", "openai-codex", "openai-responses": return .jade
        case "google": return .cobalt
        case "xai": return .graphite
        default: return nil
        }
    }

    private static let families: [(prefixes: [String], palette: AppPalette)] = [
        (["claude"], .ember),
        // The older ChatGPT green: OpenAI's logo is black.
        (["gpt", "chatgpt", "codex"], .jade),
        (["gemini", "gemma"], .cobalt),
        // Its logo has no colour either.
        (["grok"], .graphite),
    ]
}

extension Typography {
    /// The palette a session on `model` draws in.
    func palette(forModel model: String) -> AppPalette {
        matchesModel ? AppPalette.matching(model: model) ?? palette : palette
    }
}
