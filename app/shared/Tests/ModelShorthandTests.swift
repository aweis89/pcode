import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

struct ModelShorthandTests {
    @Test(arguments: [
        ("claude:claude-opus-5-6", "Opus 5.6"),
        ("claude-haiku-5-5-20260801", "Haiku 5.5"),
        ("claude-3-5-sonnet-20241022", "Sonnet 3.5"),
        ("openrouter:anthropic/claude-opus-5-6[1m]", "Opus 5.6"),
        ("openai-codex:gpt-6.3-astra", "Astra 6.3"),
        ("grok:gpt-5.5", "GPT-5.5"),
        ("google-cloud:gemini-4-neon", "Neon 4"),
        ("gemini-3.1-pro-preview", "Pro 3.1"),
        ("gemini-3.5-flash-lite", "Flash Lite 3.5"),
        ("gemini-helium", "Helium"),
        ("grok:grok-4.7", "Grok 4.7"),
        ("grok:kimi-k2.7-code", "Kimi K2.7 Code"),
        ("grok:glm-5p3-flash", "GLM 5.3 Flash"),
        ("openai:o3-mini", "o3 Mini"),
        ("local:custom", "Custom"),
        ("bedrock:global.anthropic.claude-haiku-4-5-20251001-v1:0", "Haiku 4.5"),
        ("team:pair", "pair"),
        ("chain:my-work", "my-work"),
        ("auto", "Auto"),
        ("", ""),
    ])
    func aModelIsNamedInAFewCharacters(spec: String, name: String) {
        #expect(ModelShorthand.name(spec) == name)
    }
}
