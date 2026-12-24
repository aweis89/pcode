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

    /// A missing or renamed asset would only show as a blank space.
    @Test(arguments: ProviderLogo.allCases)
    func everyLogoIsBundled(_ logo: ProviderLogo) {
        #expect(NSImage(named: logo.assetName) != nil)
    }

    @Test func modelRowsCarryTheirProvider() {
        func provider(_ id: String) -> String? {
            NativePickerView.modelText(
                TerminalPicker.Row(id: id, label: id, detail: "", marker: "", guide: "", confirm: "")).provider
        }
        #expect(provider("claude:claude-opus-5-5") == "claude")
        #expect(provider("team:duo") == "team")
        #expect(provider("no-provider") == nil)
    }
}
