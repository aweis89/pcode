import AppKit
import Testing
@testable import Pcode

struct ProviderIconTests {
    @Test func providersMapToTheirLogo() {
        #expect(ProviderLogo(provider: "claude") == .claude)
        #expect(ProviderLogo(provider: "claude@work") == .claude)
        #expect(ProviderLogo(provider: "openai-codex") == .openai)
        #expect(ProviderLogo(provider: "google-cloud") == .google)
        #expect(ProviderLogo(provider: "xai") == .grok)
        #expect(ProviderLogo(provider: "groq") == nil)
        #expect(ProviderLogo(provider: "team") == nil)
    }

    @Test func firstPartyAndSubscriptionProvidersKeepTheirOwnLogo() {
        #expect(ProviderLogo(provider: "claude", model: "claude-opus-5-5") == .claude)
        #expect(ProviderLogo(provider: "claude@work", model: "claude-opus-5-5") == .claude)
        #expect(ProviderLogo(provider: "anthropic", model: "claude-opus-5-5") == .anthropic)
        #expect(ProviderLogo(provider: "antigravity", model: "claude-opus-5-5") == .antigravity)
        #expect(ProviderLogo(provider: "antigravity", model: "gemini-4-neon") == .antigravity)
        #expect(ProviderLogo(provider: "google-cloud", model: "gemini-4-neon") == .google)
        #expect(ProviderLogo(provider: "openai-codex", model: "gpt-5") == .openai)
        #expect(ProviderLogo(provider: "xai", model: "grok-4.7") == .grok)
    }

    @Test func routersCloudsAndLocalServersResolveModelFamily() {
        // OpenRouter vendor/model specs
        #expect(ProviderLogo(provider: "openrouter", model: "anthropic/claude-sonnet-4.5:thinking") == .claude)
        #expect(ProviderLogo(provider: "openrouter", model: "openai/gpt-5") == .openai)
        #expect(ProviderLogo(provider: "openrouter", model: "google/gemini-2.5-pro:free") == .google)
        #expect(ProviderLogo(provider: "openrouter", model: "x-ai/grok-4") == .grok)
        #expect(ProviderLogo(provider: "openrouter@work", model: "anthropic/claude-opus-4") == .claude)

        // Bedrock regional & bare vendor prefixes
        #expect(ProviderLogo(provider: "bedrock", model: "us.anthropic.claude-sonnet-4-5-20250929-v1:0") == .claude)
        #expect(ProviderLogo(provider: "bedrock", model: "anthropic.claude-3-5-sonnet-20241022-v2:0") == .claude)
        #expect(ProviderLogo(provider: "bedrock-mantle", model: "openai.gpt-oss-120b-1:0") == .openai)

        // Azure, Copilot, Groq, Fireworks, Snowflake, Ollama
        #expect(ProviderLogo(provider: "azure", model: "gpt-4.1-mini") == .openai)
        #expect(ProviderLogo(provider: "azure", model: "o3-mini") == .openai)
        #expect(ProviderLogo(provider: "azure", model: "o4-mini-high") == .openai)
        #expect(ProviderLogo(provider: "snowflake", model: "openai-gpt-5.6-luna") == .openai)
        #expect(ProviderLogo(provider: "snowflake", model: "openai-gpt-6-astra") == .openai)
        #expect(ProviderLogo(provider: "github-copilot", model: "claude-sonnet-4") == .claude)
        #expect(ProviderLogo(provider: "github-copilot", model: "gpt-4.1") == .openai)
        #expect(ProviderLogo(provider: "github-copilot", model: "gemini-2.5-pro") == .google)
        #expect(ProviderLogo(provider: "ollama", model: "gemma3:27b") == .google)
        #expect(ProviderLogo(provider: "ollama", model: "gpt-oss:20b") == .openai)
        #expect(ProviderLogo(provider: "groq", model: "openai/gpt-oss-120b") == .openai)
        #expect(ProviderLogo(provider: "groq", model: "gemma2-9b-it") == .google)
        #expect(ProviderLogo(provider: "fireworks", model: "accounts/fireworks/models/gpt-oss-120b") == .openai)
    }

    @Test func unrecognizedModelsFallBackToProviderAndRespectBoundaries() {
        #expect(ProviderLogo(provider: "openrouter", model: "deepseek/deepseek-r1") == .openrouter)
        #expect(ProviderLogo(provider: "openrouter", model: "openrouter/auto") == .openrouter)
        #expect(ProviderLogo(provider: "openrouter@work", model: "meta-llama/llama-4-maverick") == .openrouter)
        #expect(ProviderLogo(provider: "ollama", model: "qwen3:32b") == .ollama)
        #expect(ProviderLogo(provider: "ollama", model: nil) == .ollama)
        #expect(ProviderLogo(provider: "bedrock", model: "us.amazon.nova-pro-v1:0") == nil)
        #expect(ProviderLogo(provider: "groq", model: "llama-3.3-70b-versatile") == nil)

        // Pseudo-providers keep their own SF Symbol even if named after a model family.
        #expect(ProviderLogo(provider: "team", model: "claude-duo") == nil)
        #expect(ProviderLogo(provider: "chain", model: "gpt-fast") == nil)

        // Boundary guards against accidental prefix matches.
        for nonMatch in ["o10-preview", "o365", "olmo-7b", "orca-2", "claudette", "gptx", ""] {
            #expect(ProviderLogo(model: nonMatch) == nil, "unexpected match for \(nonMatch)")
        }
    }

    /// A missing or renamed asset would only show as a blank space.
    @Test(arguments: ProviderLogo.allCases)
    func everyLogoIsBundled(_ logo: ProviderLogo) {
        #expect(NSImage(named: logo.assetName) != nil)
    }

    @Test func modelRowsCarryTheirProviderAndModel() {
        func rowText(_ id: String) -> NativePickerView.RowText {
            NativePickerView.modelText(
                TerminalPicker.Row(id: id, label: id, detail: "", marker: "", guide: "", confirm: ""))
        }
        let claude = rowText("claude:claude-opus-5-5")
        #expect(claude.provider == "claude" && claude.model == "claude-opus-5-5")
        let router = rowText("openrouter:anthropic/claude-sonnet-4.5")
        #expect(router.provider == "openrouter" && router.model == "anthropic/claude-sonnet-4.5")
        let team = rowText("team:claude-duo")
        #expect(team.provider == "team" && team.model == nil)
        let bare = rowText("no-provider")
        #expect(bare.provider == nil && bare.model == nil)
    }

    @Test func toolbarWidthAccountsForHybridModelLogo() {
        let withLogo = NativeSessionPaneContent.modelPillDisplay(
            model: "bedrock:us.anthropic.claude-sonnet-4-5-v1:0", team: nil)!
        let withoutLogo = NativeSessionPaneContent.modelPillDisplay(
            model: "bedrock:us.amazon.nova-pro-v1:0", team: nil)!
        let widthWith = ComposerToolbarLayout.modelWidth(
            withLogo, showsProvider: true, showsWorker: false, isFallback: false, showsChevron: true, showsLogo: true)
        let widthWithHidden = ComposerToolbarLayout.modelWidth(
            withLogo, showsProvider: true, showsWorker: false, isFallback: false, showsChevron: true, showsLogo: false)
        let widthWithout = ComposerToolbarLayout.modelWidth(
            withoutLogo, showsProvider: true, showsWorker: false, isFallback: false, showsChevron: true, showsLogo: true)
        let widthWithoutHidden = ComposerToolbarLayout.modelWidth(
            withoutLogo, showsProvider: true, showsWorker: false, isFallback: false, showsChevron: true, showsLogo: false)
        #expect(widthWith > widthWithHidden)
        #expect(widthWithout == widthWithoutHidden)

        // Shortened labels (paired-worker GPT/Gemini or other Claude families) still reserve
        // logo width when `logoModel` carries the raw model ID.
        let paired = NativeSessionPaneContent.modelPillDisplay(
            model: "azure:gpt-4.1-mini", team: nil,
            worker: EffectiveWorker(spec: "azure:gpt-4.1", source: .session))!
        #expect(paired.model == "Mini 4.1")
        let pairedWithLogo = ComposerToolbarLayout.modelWidth(
            paired, showsProvider: true, showsWorker: true, isFallback: false, showsChevron: true,
            showsLogo: true, logoModel: "gpt-4.1-mini")
        let pairedWithoutLogo = ComposerToolbarLayout.modelWidth(
            paired, showsProvider: true, showsWorker: true, isFallback: false, showsChevron: true,
            showsLogo: false, logoModel: "gpt-4.1-mini")
        #expect(pairedWithLogo > pairedWithoutLogo)

        let fable = NativeSessionPaneContent.modelPillDisplay(
            model: "heroku:claude-fable-5-1", team: nil)!
        #expect(fable.model == "Fable 5.1")
        let fableContent = ComposerToolbarLayout.Content(model: fable, logoModel: "claude-fable-5-1")
        let wide = ComposerToolbarLayout.preset(.wide)
        #expect(
            ComposerToolbarLayout.requiredWidth(fableContent, layout: wide, scale: 1)
                > ComposerToolbarLayout.requiredWidth(
                    ComposerToolbarLayout.Content(model: fable), layout: wide, scale: 1))
    }
}
