import Testing
@testable import Pcode

struct SettingsPaneTests {
    /// Callers open Settings with each pane's own `tab` constant; each must land on its pane.
    @Test func paneTabConstantsResolveToTheirPanes() {
        #expect(SettingsPane(tag: AgentsSettingsPane.tab) == .agents)
        #expect(SettingsPane(tag: NotificationSettingsPane.tab) == .notifications)
        #expect(SettingsPane(tag: LSPSettingsPane.tab) == .languageServers)
        #expect(SettingsPane(tag: EditorSettingsPane.tab) == .editor)
        #expect(SettingsPane(tag: MemorySettingsPane.tab) == .memory)
        #expect(SettingsPane(tag: "profiles") == .profiles)
        #expect(SettingsPane(tag: ProvidersSettingsPane.tab) == .providers)
    }

    /// Tags saved by older builds still open somewhere sensible.
    @Test func retiredTagsResolve() {
        #expect(SettingsPane(tag: "routing") == .agents)
        #expect(SettingsPane(tag: "advanced") == .editor)
        #expect(SettingsPane(tag: "no-such-pane") == .general)
    }

    @Test func sidebarListsEveryPaneOnce() {
        let listed = SettingsPane.groups.flatMap { $0 }
        #expect(listed.count == SettingsPane.allCases.count)
        #expect(Set(listed) == Set(SettingsPane.allCases))
    }
}
