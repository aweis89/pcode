import SwiftUI

/// The logo of a model provider, bundled in `Assets.xcassets/Providers` (artwork from
/// T3 Code, github.com/pingdotgg/t3code; its license ships as `T3Code-LICENSE.txt`).
/// Color logos keep their own colors; the black-and-white ones are template images and
/// take the foreground style they are given.
enum ProviderLogo: String, CaseIterable {
    case anthropic, antigravity, google, grok, ollama, openai, openrouter
    /// Not `claude`: a global gitignore for `CLAUDE.*` would silently drop `claude.imageset`.
    case claude = "claude-code"

    /// First-party and subscription providers keep their own logo so the pill still tells
    /// apart a subscription, an API key and a hosted route even when the provider's name
    /// is hidden in a narrow toolbar.
    private static let ownLogoProviders: Set<Substring> = [
        "anthropic", "antigravity", "claude", "google", "google-cloud",
        "grok", "openai", "openai-chat", "openai-codex", "openai-responses", "xai",
    ]

    /// Non-provider pseudo-ids in the model picker that have their own SF Symbol.
    private static let nonProviders: Set<Substring> = [
        "team", "chain", Substring(AutoPickInfo.spec), Substring(ModelPickerWorkers.sameID),
    ]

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

    /// Hybrid lookup for a `provider:model` pair: first-party and subscription providers
    /// keep their own logo, while multi-model routers, clouds and local servers show the
    /// model family's logo when recognized and fall back to the provider's logo.
    init?(provider id: String, model: String?) {
        let base = id.prefix(while: { $0 != "@" })
        if Self.nonProviders.contains(base) { return nil }
        if Self.ownLogoProviders.contains(base) {
            self.init(provider: id)
            return
        }
        if let model, let family = Self(model: model) {
            self = family
            return
        }
        self.init(provider: id)
    }

    /// Infers a bundled model-family logo from a raw model ID across gateway (`vendor/model`),
    /// Bedrock (`us.anthropic.claude-...`), tagged (`gemma3:27b`), and bare (`gpt-4o`) forms.
    init?(model id: String) {
        let raw = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !raw.isEmpty else { return nil }

        let slashes = raw.split(separator: "/")
        if let vendor = slashes.dropLast().last, let logo = Self.vendorFamily(vendor) {
            self = logo
            return
        }

        let leaf = slashes.last ?? Substring(raw)
        let name = leaf.prefix(while: { $0 != ":" })
        let dotParts = name.split(separator: ".")
        if dotParts.count >= 2 {
            for prefix in dotParts.dropLast() {
                if let logo = Self.vendorFamily(prefix) {
                    self = logo
                    return
                }
            }
        }

        if Self.matchesPrefix(name, "claude")
            || Self.matchesVersionedPrefix(name, "opus")
            || Self.matchesVersionedPrefix(name, "sonnet")
            || Self.matchesVersionedPrefix(name, "haiku")
        {
            self = .claude
        } else if Self.matchesPrefix(name, "gpt", allowDigit: true)
            || Self.matchesPrefix(name, "chatgpt")
            || Self.matchesPrefix(name, "codex")
            || Self.matchesPrefix(name, "o1")
            || Self.matchesPrefix(name, "o3")
            || Self.matchesPrefix(name, "o4")
        {
            self = .openai
        } else if Self.matchesPrefix(name, "gemini", allowDigit: true)
            || Self.matchesPrefix(name, "gemma", allowDigit: true)
        {
            self = .google
        } else if Self.matchesPrefix(name, "grok", allowDigit: true) {
            self = .grok
        } else {
            return nil
        }
    }

    private static func vendorFamily(_ vendor: Substring) -> Self? {
        switch vendor {
        case "anthropic": .claude
        case "openai": .openai
        case "google": .google
        case "x-ai", "xai": .grok
        default: nil
        }
    }

    private static func matchesPrefix(_ name: Substring, _ prefix: String, allowDigit: Bool = false) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        guard let next = rest.first else { return true }
        return next == "-" || next == "_" || next == "." || next == " "
            || (allowDigit && next.isASCII && next.isNumber)
    }

    /// Matches Claude's shortened display labels (`Opus 4.6`, `Sonnet (latest)`), requiring
    /// a version digit or `(latest)` after the space so unrelated names don't match.
    private static func matchesVersionedPrefix(_ name: Substring, _ prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        guard let sep = rest.first, sep == " " || sep == "-" else { return false }
        let after = rest.dropFirst()
        if after == "(latest)" || after == "latest" { return true }
        return after.first.map { $0.isASCII && $0.isNumber } ?? false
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

/// A model picker row's leading icon: the provider's or model family's logo, or a symbol
/// of the same width for a team, a chain, "Same as lead" or an unrecognized model, so the
/// names stay aligned.
struct ModelRowIcon: View {
    let provider: String
    var model: String?

    var body: some View {
        Group {
            if let logo = ProviderLogo(provider: provider, model: model) {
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
