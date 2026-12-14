import Testing
@testable import Ghostty

struct PCodeSettingsPaneTests {
    /// Callers open Settings with each pane's own `tab` constant; each must land on its pane.
    @Test func paneTabConstantsResolveToTheirPanes() {
        #expect(PCodeSettingsPane(tag: PCodeAgentsSettingsPane.tab) == .agents)
        #expect(PCodeSettingsPane(tag: PCodeNotificationSettingsPane.tab) == .notifications)
        #expect(PCodeSettingsPane(tag: PCodeLSPSettingsPane.tab) == .languageServers)
        #expect(PCodeSettingsPane(tag: PCodeEditorSettingsPane.tab) == .editor)
        #expect(PCodeSettingsPane(tag: "profiles") == .profiles)
    }

    /// Tags saved by older builds still open somewhere sensible.
    @Test func retiredTagsResolve() {
        #expect(PCodeSettingsPane(tag: "routing") == .agents)
        #expect(PCodeSettingsPane(tag: "advanced") == .editor)
        #expect(PCodeSettingsPane(tag: "no-such-pane") == .general)
    }

    @Test func sidebarListsEveryPaneOnce() {
        let listed = PCodeSettingsPane.groups.flatMap { $0 }
        #expect(listed.count == PCodeSettingsPane.allCases.count)
        #expect(Set(listed) == Set(PCodeSettingsPane.allCases))
    }
}
