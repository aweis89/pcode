import AppKit
import Testing
@testable import Pcode

struct PCodeProviderIconTests {
    @Test func providersMapToTheirLogo() {
        #expect(PCodeProviderLogo(provider: "claude") == .claude)
        #expect(PCodeProviderLogo(provider: "claude@work") == .claude)
        #expect(PCodeProviderLogo(provider: "openai-codex") == .openai)
        #expect(PCodeProviderLogo(provider: "google-cloud") == .google)
        #expect(PCodeProviderLogo(provider: "xai") == .grok)
        #expect(PCodeProviderLogo(provider: "groq") == nil)
        #expect(PCodeProviderLogo(provider: "team") == nil)
    }

    /// A missing or renamed asset would only show as a blank space.
    @Test(arguments: PCodeProviderLogo.allCases)
    func everyLogoIsBundled(_ logo: PCodeProviderLogo) {
        #expect(NSImage(named: logo.assetName) != nil)
    }

    @Test func modelRowsCarryTheirProvider() {
        func provider(_ id: String) -> String? {
            PCodeNativePickerView.modelText(
                PCodePicker.Row(id: id, label: id, detail: "", marker: "", guide: "", confirm: "")).provider
        }
        #expect(provider("claude:claude-opus-5-5") == "claude")
        #expect(provider("team:duo") == "team")
        #expect(provider("no-provider") == nil)
    }
}
