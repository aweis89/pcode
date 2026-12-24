import SwiftUI

/// The logo of a model provider, bundled in `Assets.xcassets/Providers` (artwork from
/// T3 Code, github.com/pingdotgg/t3code; its license ships as `T3Code-LICENSE.txt`).
/// Color logos keep their own colors; the black-and-white ones are template images and
/// take the foreground style they are given.
enum ProviderLogo: String, CaseIterable {
    case anthropic, antigravity, google, grok, ollama, openai, openrouter
    /// Not `claude`: a global gitignore for `CLAUDE.*` would silently drop `claude.imageset`.
    case claude = "claude-code"

    /// `id` is a model spec's provider, with or without its account (`claude@work`).
    /// Nil for a provider without a bundled logo.
    init?(provider id: String) {
        switch id.prefix(while: { $0 != "@" }) {
        case "anthropic": self = .anthropic
        case "antigravity": self = .antigravity
        case "claude": self = .claude
        case "google", "google-cloud": self = .google
        case "grok", "xai": self = .grok
        case "ollama": self = .ollama
        case "openai", "openai-chat", "openai-codex", "openai-responses": self = .openai
        case "openrouter": self = .openrouter
        default: return nil
        }
    }

    var assetName: String { "Providers/\(rawValue)" }
}

/// Decorative: the provider's name is always in the text or accessibility label beside it.
struct ProviderLogoView: View {
    let logo: ProviderLogo
    let size: CGFloat

    var body: some View {
        Image(logo.assetName)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A model picker row's leading icon: the provider's logo, or a symbol of the same width
/// for a team, a chain, "Same as lead" or a provider without one, so the names stay aligned.
struct ModelRowIcon: View {
    let provider: String

    var body: some View {
        Group {
            if let logo = ProviderLogo(provider: provider) {
                ProviderLogoView(logo: logo, size: 15)
            } else {
                Image(systemName: Self.symbol(provider))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 18)
    }

    static func symbol(_ provider: String) -> String {
        switch provider {
        case "team": "person.2"
        case AutoPickInfo.spec: "wand.and.stars"
        case "chain": "link"
        case ModelPickerWorkers.sameID: "equal"
        default: "cpu"
        }
    }
}
