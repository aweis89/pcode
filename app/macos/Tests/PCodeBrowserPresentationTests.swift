import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeBrowserPresentationTests {
    @Test func changingFocusDoesNotRefileTabsOrReplaceEitherSelection() throws {
        let registry = PCodeBrowserRegistry(file: nil, settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { registry.stop() }
        let first = registry.activeSpace
        let a = registry.globalStore(for: first.id)
        let second = registry.addSpace(name: "Second")
        let b = registry.globalStore(for: second.id)
        registry.sync(global: b, sessions: [])
        let firstTab = a.newTab()
        registry.selectSpace(first.id)
        let secondTab = b.newTab()
        registry.sync(global: a, sessions: [])
        #expect(registry.globalStore(for: second.id) === b)
        #expect(registry.sidebarRows(in: first) == [firstTab.id])
        #expect(registry.sidebarRows(in: second) == [secondTab.id])
        registry.setSidebarRows([], in: second.id)
        #expect(registry.sidebarRows == [firstTab.id])
        #expect(a.activeTab === firstTab)
        #expect(b.activeTab === secondTab)
        registry.move(firstTab.id, toFolder: "Docs")
        registry.move([firstTab.id], toSpace: second.id)
        #expect(b.activeTab === secondTab)
        #expect(!a.tabs.contains { $0 === firstTab })
        #expect(b.tabs.contains { $0 === firstTab })
        let moved = try #require(registry.entries.first { $0.id == firstTab.id })
        #expect(moved.folder == "Docs" && moved.spaceID == second.id)
        registry.deleteSpace(second.id)
        #expect(registry.globalStores.count == 1)
        #expect(a.tabs.contains { $0 === firstTab })
        #expect(a.tabs.contains { $0 === secondTab })
        #expect(registry.entries.count == 2)
        #expect(registry.closedTabs.isEmpty)
    }

    @Test func bothStoresSurviveRestartAndEarlyFlush() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tabs.json")
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let registry = PCodeBrowserRegistry(file: file, settings: settings)
        let first = registry.activeSpaceID
        let a = registry.globalStore(for: first)
        registry.sync(global: a, sessions: [])
        registry.restore()
        let older = a.newTab()
        older.currentURLString = "https://example.org/older"
        let second = registry.addSpace(name: "Second").id
        let b = registry.globalStore(for: second)
        b.newTab().currentURLString = "https://example.org/second"
        let latest = a.newTab()
        latest.currentURLString = "https://example.org/latest"
        registry.move(latest.id, toFolder: "Latest")
        registry.stop()
        #expect(older.isClosed && latest.isClosed)

        let restored = PCodeBrowserRegistry(file: file, settings: settings)
        defer { restored.stop() }
        #expect(restored.activeSpaceID == second)
        let initial = restored.globalStore(for: second)
        restored.sync(global: initial, sessions: [])
        restored.flush()
        restored.restore()
        restored.restore()
        let hidden = restored.globalStore(for: first)
        #expect(hidden.tabs.count == 2)
        #expect(initial.tabs.count == 1)
        #expect(restored.entries.count == 3)
        let selected = try #require(restored.entries.first { $0.id == hidden.activeTabID })
        #expect(selected.folder == "Latest" && selected.spaceID == first)
        #expect(selected.url.hasSuffix("/latest"))
        #expect(restored.entries.first { $0.id == initial.activeTabID }?.spaceID == second)
    }

    @Test func projectMembershipAndNewTabIdentityAreIndependentOfFocus() throws {
        guard PCodeBrowserSettingsStore.canCreateProfiles else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let profile = try #require(settings.addProfile(name: "Project"))
        settings.setDefaultProfile(profile.id, forProject: "/project")
        let session = PCodeInspectorBrowserStore(projectPath: "/project", settings: settings)
        let registry = PCodeBrowserRegistry(file: nil, settings: settings)
        defer { registry.stop(); session.teardown() }
        let first = registry.activeSpaceID
        registry.updateSpace(first) {
            $0.projectScope = .explicit([])
            $0.profileID = profile.id
        }
        let a = registry.globalStore(for: first)
        let second = registry.addSpace(name: "Other")
        registry.updateSpace(second.id) { $0.projectScope = .explicit(["/project"]) }
        let b = registry.globalStore(for: second.id)
        registry.sync(global: b, sessions: [(UUID(), { "Project" }, session)])
        let generic = registry.newTab(in: a, inheritingFrom: a)
        #expect(generic.historyProfileID == profile.id)
        let connected = registry.newTab(in: session, inheritingFrom: b)
        #expect(connected.historyProfileID == profile.id)
        let entry = try #require(registry.entries.first { $0.id == connected.id })
        #expect(entry.belongs(to: registry.activeSpace))
        registry.selectSpace(first)
        #expect(!entry.belongs(to: registry.activeSpace))
        #expect(registry.sidebarRows == [generic.id])
        registry.updateSpace(first) { $0.projectScope = .explicit(["/project"]) }
        #expect(entry.belongs(to: registry.activeSpace))
        #expect(entry.store === session)
    }
}
