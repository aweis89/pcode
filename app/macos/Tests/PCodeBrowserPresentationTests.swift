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
        // A later use isn't necessarily a selection, and connected tabs from
        // the same Space also restore to its standalone store.
        registry.touch(older.id)
        let session = PCodeInspectorBrowserStore(projectPath: "/project", settings: settings)
        defer { session.teardown() }
        registry.sync(global: b, sessions: [(UUID(), { "Session" }, session)])
        session.newTab().currentURLString = "https://example.org/session"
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
        #expect(initial.tabs.count == 2)
        #expect(initial.activeTab.currentURLString.hasSuffix("/second"))
        #expect(restored.entries.count == 4)
        #expect(hidden.tabs.allSatisfy { !$0.hasWebView })
        let selected = try #require(restored.entries.first { $0.id == hidden.activeTabID })
        #expect(selected.folder == "Latest" && selected.spaceID == first)
        #expect(selected.url.hasSuffix("/latest"))
        #expect(restored.entries.first { $0.id == initial.activeTabID }?.spaceID == second)
    }

    @Test func legacyTabsMigrateBySpaceAndFavoriteWithoutLosingPins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tabs.json")
        let first = UUID(), second = UUID(), favorite = UUID(), profile = PCodeBrowserProfile.defaultID
        // The old browser-only format had neither project membership nor a selection flag.
        let spaces = """
        {"spaces":[{"id":"\(first)","name":"A"},{"id":"\(second)","name":"B","profileID":"\(profile)"}],
         "activeSpaceID":"\(second)","favorites":[{"id":"\(favorite)","profileID":"\(profile)",
         "url":"https://example.org/fav","spaceID":"\(second)"}]}
        """
        let tabs = """
        [{"profileID":"\(profile)","url":"https://example.org/a","spaceID":"\(first)","pinned":false},
         {"profileID":"\(profile)","url":"https://example.org/b","spaceID":"\(second)","pinned":true},
         {"profileID":"\(profile)","url":"https://example.org/old","pinned":false},
         {"profileID":"\(profile)","url":"https://example.org/fav","spaceID":"\(first)","favoriteID":"\(favorite)","pinned":false},
         {"profileID":"\(profile)","url":"https://example.org/pin","spaceID":"\(second)","pinned":true,"dormant":true}]
        """
        try Data(spaces.utf8).write(to: PCodeBrowserRegistry.spacesFile(for: file))
        try Data(tabs.utf8).write(to: file)
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        for _ in 0..<2 {
            let registry = PCodeBrowserRegistry(file: file, settings: settings)
            defer { registry.stop() }
            #expect(registry.spaces.map(\.id) == [first, second])
            #expect(registry.activeSpaceID == second)
            #expect(registry.activeSpace.profileID == profile)
            #expect(registry.spaces.allSatisfy { $0.includesProject("/project") })
            let b = registry.globalStore(for: second)
            registry.sync(global: b, sessions: [])
            registry.restore()
            let a = registry.globalStore(for: first)
            #expect(a.tabs.count == 2 && b.tabs.count == 2)
            #expect(a.activeTab.currentURLString.hasSuffix("/a"))
            #expect(b.activeTab.currentURLString.hasSuffix("/b"))
            #expect(registry.entries.first { $0.id == b.activeTabID }?.pinned == true)
            #expect(registry.tab(for: favorite)?.store === b)
            #expect(registry.dormant.map(\.spaceID) == [second])
        }
    }

    @Test func closeShortcutAndUnsharingUseTheOriginatingSpace() throws {
        let registry = PCodeBrowserRegistry(file: nil, settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { registry.stop() }
        let first = registry.activeSpaceID
        let a = registry.globalStore(for: first)
        let second = registry.addSpace(name: "Second").id
        let b = registry.globalStore(for: second)
        registry.sync(global: b, sessions: [])
        let page = a.newTab()
        page.currentURLString = "https://example.org/favorite"
        let favorite = try #require(registry.addFavorite(from: page.id, in: first))
        registry.setFavoriteShared(favorite.id, true)
        let selected = b.newTab()
        registry.selectSpace(first)
        #expect(registry.open(favorite: favorite.id, in: second)?.tab === page)
        registry.setFavoriteShared(favorite.id, false, in: second)
        #expect(registry.tab(for: favorite.id)?.store === b)
        #expect(b.activeTab === selected)
        b.closeTab(page.id)
        let reopened = try #require(registry.open(favorite: favorite.id, in: first))
        #expect(reopened.store === b)
        for (store, path) in [(a, "a"), (b, "b")] {
            let closed = store.newTab()
            closed.currentURLString = "https://example.org/\(path)"
            registry.refresh()
            store.closeTab(closed.id)
            registry.refresh()
        }
        #expect(registry.popClosedTab(in: first)?.url.hasSuffix("/a") == true)
        #expect(registry.popClosedTab(in: first) == nil)
        let third = registry.addSpace(name: "Third").id
        registry.deleteSpace(second)
        // A detached window still holds the deleted ID. Both its shortcuts
        // and its returning tabs must follow the heir, not the key window.
        #expect(registry.activeSpaceID == third)
        #expect(registry.resolvedSpaceID(second) == first)
        #expect(registry.globalStore(for: second) === a)
        #expect(registry.popClosedTab(in: first)?.url.hasSuffix("/b") == true)
        registry.deleteSpace(first)
        #expect(registry.resolvedSpaceID(second) == third)
    }

    @Test func deletingSpaceWaitsForIncomingSessionTransfer() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let registry = PCodeBrowserRegistry(file: nil, settings: settings)
        defer { registry.stop() }
        let first = registry.globalStore(for: registry.activeSpaceID)
        let second = registry.addSpace(name: "Second").id
        let destination = registry.globalStore(for: second)
        let session = PCodeInspectorBrowserStore(projectPath: "/project", settings: settings)
        let tab = session.newTab()
        await tab.withAgentActionLock {
            session.retireTabs(to: destination)
            registry.deleteSpace(second)
            #expect(registry.spaces.count == 2)
        }
        #expect(destination.activeTab === tab)
        registry.deleteSpace(second)
        #expect(registry.spaces.count == 1)
        #expect(first.activeTab === tab)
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
        a.configurePlaceholder(profileID: profile.id)
        #expect(a.isPristineBlank && a.activeTab.historyProfileID == profile.id)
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
