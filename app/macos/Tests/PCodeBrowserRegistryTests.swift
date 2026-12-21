import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserRegistryTests {
    private func settle() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func backgroundLinkFromSavedPeekLeavesTheSelectedTabAlone() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        let registry = PCodeBrowserRegistry(file: nil)
        defer { registry.stop(); global.teardown() }
        registry.sync(global: global, sessions: [])
        let selected = global.newTab()
        let url = URL(string: "https://example.org/peek")!
        let tab = try #require(registry.openExternalLink(
            url, profileID: PCodeBrowserProfile.defaultID, in: registry.activeSpaceID, activate: false))
        #expect(tab.addressBarText == url.absoluteString)
        #expect(global.activeTabID == selected.id)
    }

    @Test func rapidSelectionSwitchesImmediatelyButDefersRecencyUntilTheNextTurn() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        defer { global.teardown(); session.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [(UUID(), { "Research" }, session)])
        let first = global.newTab()
        let second = global.newTab()
        let other = session.newTab()
        await settle()
        let before = registry.entries.map(\.id)

        registry.selectTab(first.id, in: global)
        #expect(global.activeTabID == first.id)
        registry.selectTab(second.id, in: global)
        #expect(global.activeTabID == second.id)
        #expect(registry.entries.map(\.id) == before)
        await settle()
        #expect(registry.entries.first?.id == second.id)

        // Already active in its own store, but newly focused in the split.
        registry.selectTab(other.id, in: session)
        #expect(registry.entries.first?.id == second.id)
        await settle()
        #expect(registry.entries.first?.id == other.id)
    }

    @Test func contextualGlobalTabKeepsActualProfileButNotSessionProjectOrPin() throws {
        guard PCodeBrowserSettingsStore.canCreateProfiles else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let profile = try #require(settings.addProfile(name: "Other"))
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [(UUID(), { "Research" }, session)])
        let opener = session.newTab(profileID: profile.id)
        registry.togglePin(opener.id)
        #expect(registry.entries.first { $0.id == opener.id }?.projectPath == "/tmp/demo")

        registry.newTab(in: global, inheritingFrom: session)
        let entry = try #require(registry.entries.first { $0.id == global.activeTabID })
        #expect(entry.projectPath == nil)
        #expect(entry.tab.profileID == profile.id)
        #expect(entry.sessionID == nil)
        #expect(!entry.pinned)
        #expect(session.activeTabID == opener.id)
    }

    @Test func contextualSideTabDerivesProjectFromConnectedSession() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        let paneID = UUID()
        registry.sync(global: global, sessions: [(paneID, { "Research" }, session)])
        let opener = session.newTab()

        registry.newTab(in: session, inheritingFrom: session)
        let entry = try #require(registry.entries.first { $0.id == session.activeTabID })
        #expect(entry.id != opener.id)
        #expect(entry.projectPath == "/tmp/demo")
        #expect(entry.sessionID == paneID)
    }

    @Test func tracksBackgroundTabsAndDerivesProjectFromConnectedSessionAcrossTransfers() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        let paneID = UUID()
        registry.sync(global: global, sessions: [(paneID, { "Research" }, session)])
        #expect(registry.entries.isEmpty)
        let first = session.newTab()
        let second = session.newTab()
        await settle()
        #expect(registry.entries.map(\.id) == [second.id, first.id])
        first.pageTitle = "Documentation"
        first.currentURLString = "https://example.org/guide"
        await settle()
        let entry = try #require(registry.entries.last)
        #expect(entry.sessionID == paneID)
        #expect(entry.projectPath == "/tmp/demo")
        #expect(entry.matches("GUIDE  research doc demo"))
        #expect(!entry.matches("guide missing"))
        session.selectTab(first.id)
        await settle()
        #expect(registry.entries.first?.id == first.id)
        registry.togglePin(first.id)
        #expect(session.transferTab(first.id, to: global) === first)
        await settle()
        let detached = try #require(registry.entries.first { $0.id == first.id })
        #expect(detached.sessionID == nil)
        #expect(detached.store === global)
        #expect(detached.projectPath == nil)
        #expect(detached.pinned)
        #expect(global.transferTab(first.id, to: session) === first)
        await settle()
        let reattached = try #require(registry.entries.first { $0.id == first.id })
        #expect(reattached.sessionID == paneID)
        #expect(reattached.projectPath == "/tmp/demo")
        registry.touch(second.id)
        #expect(registry.entries.first?.id == second.id)
        session.closeTab(first.id)
        await settle()
        #expect(registry.entries.map(\.id) == [second.id])
    }

    @Test func shutdownDoesNotOverwriteTabsWithTeardownBlanks() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false,
                                               settings: PCodeBrowserProfileTrustTests.makeSettings())
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        let tab = global.newTab()
        registry.togglePin(tab.id)
        registry.stop()
        global.teardown()
        await settle()
        registry.flush()
        registry.sync(global: global, sessions: [])
        registry.restore()
        #expect(registry.entries.count == 1)
        #expect(registry.entries.first?.pinned == true)
        #expect(registry.entries.first?.projectPath == nil)
        registry.stop()
        global.teardown()
    }

    @Test func flushScrubsURLsAndDoesNotSavePageOrSessionText() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [(UUID(), { "private-session" }, session)])
        let tab = session.newTab()
        tab.currentURLString = "https://private-user:private-password@example.org/?code=private-code&q=public#private"
        tab.pageTitle = "private-title"
        tab.addressBarText = "private-edit"
        session.newTab().currentURLString = "file:///private-file"
        registry.flush()
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(!saved.contains("private"))
        #expect(!saved.contains("projectPath"))
        #expect(!saved.contains("/tmp/demo"))
        #expect(saved.contains("q=public"))
    }

    @Test func restoreOnlyOnceIntoHumanStoreWithoutMissingProfiles() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let profile = try #require(settings.addProfile(name: "Temporary"))
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        do {
            let registry = PCodeBrowserRegistry(file: file)
            registry.sync(global: global, sessions: [(UUID(), { "Session" }, session)])
            let tab = session.newTab(profileID: PCodeBrowserProfile.defaultID)
            registry.togglePin(tab.id)
            session.newTab(profileID: profile.id, activate: false)
            session.newTab(profileID: PCodeBrowserProfile.defaultID, activate: false)
            registry.flush()
        }
        settings.deleteProfile(profile.id)
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        registry.restore()
        registry.restore()
        #expect(global.tabs.count == 2)
        #expect(registry.entries.count == 2)
        let entry = try #require(registry.entries.first)
        #expect(global.activeTabID == entry.id)
        #expect(entry.pinned)
        #expect(entry.projectPath == nil)
        #expect(entry.sessionID == nil)
        #expect(entry.store === global)
        #expect(!entry.store.supportsAgent)
    }

    @Test func tabListKeepsOpeningOrderAndGroupsFoldersBeforeSessions() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        let paneID = UUID()
        registry.sync(global: global, sessions: [(paneID, { "Research" }, session)])
        let first = global.newTab()
        let second = global.newTab()
        let agent = session.newTab()
        let filed = session.newTab()
        await settle()
        registry.move(filed.id, toFolder: "  Release  ")
        registry.move(second.id, toFolder: "   ")
        global.selectTab(first.id)
        await settle()

        // Recency reorders `entries` (the switcher), never the Tabs view.
        #expect(registry.entries.first?.id == first.id)
        let list = PCodeBrowserTabList(registry.entries)
        #expect(list.loose.map(\.id) == [second.id, first.id])
        #expect(list.folders.map(\.name) == ["Release"])
        #expect(list.folders.first?.entries.map(\.id) == [filed.id])
        #expect(list.sessions.map(\.name) == ["Research"])
        #expect(list.sessions.first?.entries.map(\.id) == [agent.id])
        #expect(registry.entries.first { $0.id == filed.id }?.matches("release") == true)

        global.selectTab(second.id)
        registry.move(second.id, toFolder: "Release")
        registry.newTab(in: global, inheritingFrom: global)
        #expect(registry.entries.first { $0.id == global.activeTabID }?.folder == "Release")
        global.closeTab(global.activeTabID)
        registry.move(second.id, toFolder: nil)
        await settle()

        registry.renameFolder("Release", to: "Ship")
        #expect(PCodeBrowserTabList(registry.entries).folders.map(\.name) == ["Ship"])
        registry.renameFolder("Ship", to: nil)
        let ungrouped = PCodeBrowserTabList(registry.entries)
        #expect(ungrouped.folders.isEmpty)
        #expect(ungrouped.sessions.first?.entries.map(\.id) == [filed.id, agent.id])
    }

    @Test func bulkMovesReorderAndGroupBySiteKeepTheTabsViewInOrder() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let tabs = (0..<4).map { _ in global.newTab() }
        tabs[0].currentURLString = "https://www.example.org/a"
        tabs[1].currentURLString = "https://example.org/b"
        tabs[2].currentURLString = "https://other.test/"
        await settle()
        func loose() -> [UUID] { PCodeBrowserTabList(registry.entries).loose.map(\.id) }
        #expect(loose() == tabs.reversed().map(\.id))

        // Dragging the bottom two onto the top row puts them above it, in drag order.
        registry.reorder([tabs[1].id, tabs[0].id], before: tabs[3].id)
        #expect(loose() == [tabs[1].id, tabs[0].id, tabs[3].id, tabs[2].id])
        registry.reorder([tabs[1].id], before: nil)
        #expect(loose() == [tabs[0].id, tabs[3].id, tabs[2].id, tabs[1].id])
        // Tabs opened later still land on top.
        let fresh = global.newTab()
        await settle()
        #expect(loose().first == fresh.id)
        global.closeTab(fresh.id)
        await settle()

        registry.setPinned([tabs[2].id, tabs[3].id], true)
        #expect(registry.entries.filter(\.pinned).count == 2)
        registry.setPinned([tabs[2].id, tabs[3].id], false)

        registry.groupBySite(tabs.map(\.id))
        let list = PCodeBrowserTabList(registry.entries)
        #expect(list.folders.map(\.name) == ["example.org"])
        #expect(Set(list.folders.first?.entries.map(\.id) ?? []) == [tabs[0].id, tabs[1].id])
        // A site with one tab, or no site at all, stays loose.
        #expect(Set(list.loose.map(\.id)) == [tabs[2].id, tabs[3].id])

        registry.move([tabs[2].id, tabs[3].id], toFolder: " Later ")
        #expect(PCodeBrowserTabList(registry.entries).folders.map(\.name) == ["example.org", "Later"])
        #expect(PCodeBrowserTabList(registry.entries).visibleIDs(collapsed: ["folder:Later"]).count == 2)
    }

    @Test func foldersAndOpeningOrderSurviveRestart() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        do {
            let registry = PCodeBrowserRegistry(file: file)
            registry.sync(global: global, sessions: [])
            let older = global.newTab()
            older.currentURLString = "https://example.org/older"
            let newer = global.newTab()
            newer.currentURLString = "https://example.org/newer"
            await settle()
            registry.move(older.id, toFolder: "Docs")
            registry.touch(older.id)
            registry.flush()
            registry.stop()
        }
        let restoredStore = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { restoredStore.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: restoredStore, sessions: [])
        registry.restore()
        let byURL = Dictionary(registry.entries.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let older = try #require(byURL["https://example.org/older"])
        let newer = try #require(byURL["https://example.org/newer"])
        #expect(older.folder == "Docs")
        #expect(newer.folder == nil)
        #expect(newer.order > older.order)
        #expect(registry.entries.first?.id == older.id)
    }

    /// Saves three tabs (the last one active) to `file`.
    private func saveThreeTabs(to file: URL, settings: PCodeBrowserSettingsStore) async {
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        for path in ["one", "two", "three"] {
            global.newTab().currentURLString = "https://example.org/\(path)"
            await settle()
        }
        registry.flush()
        registry.stop()
    }

    @Test func restoreBuildsWebViewsOnlyForTheActiveTab() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        await saveThreeTabs(to: file, settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        registry.restore()
        defer { registry.stop() }

        #expect(global.tabs.count == 3)
        #expect(global.activeTab.currentURLString == "https://example.org/three")
        #expect(global.activeTab.hasWebView)
        #expect(global.activeTab.deferredURL == nil)
        let background = global.tabs.filter { $0.id != global.activeTabID }
        #expect(background.count == 2)
        for tab in background {
            #expect(!tab.hasWebView)
            #expect(tab.deferredURL?.absoluteString == tab.currentURLString)
            #expect(tab.addressBarText == tab.currentURLString)
            #expect(tab.displayTitle == "example.org")
            #expect(tab.defaultBrowserURL?.absoluteString == tab.currentURLString)
        }
        #expect(Set(registry.entries.map(\.url)) == [
            "https://example.org/one", "https://example.org/two", "https://example.org/three",
        ])
        // UI, persistence and selection don't build them.
        await settle()
        registry.flush()
        let first = try #require(background.first { $0.currentURLString == "https://example.org/one" })
        global.selectTab(first.id)
        #expect(!first.hasWebView)
        #expect(background.allSatisfy { !$0.hasWebView })
    }

    @Test func restoreWithHiddenBrowserDefersActiveTabAndContentBlockerUntilShown() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        await saveThreeTabs(to: file, settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }

        var browserVisible = false
        var contentBlockerPrepared = 0
        let registry = PCodeBrowserRegistry(file: file, isGlobalBrowserVisible: { browserVisible })
        registry.prepareContentBlocker = { contentBlockerPrepared += 1 }
        registry.sync(global: global, sessions: [])
        registry.restore()
        defer { registry.stop() }

        #expect(global.tabs.count == 3)
        #expect(global.activeTab.currentURLString == "https://example.org/three")
        #expect(!global.activeTab.hasWebView)
        #expect(global.activeTab.isUnloaded)
        #expect(global.activeTab.deferredURL?.absoluteString == "https://example.org/three")
        #expect(global.tabs.allSatisfy { !$0.hasWebView })
        #expect(contentBlockerPrepared == 0)
        #expect(Set(registry.entries.map(\.url)) == [
            "https://example.org/one", "https://example.org/two", "https://example.org/three",
        ])

        // Flushing while hidden keeps all tabs deferred without creating any WebViews.
        await settle()
        registry.flush()
        #expect(global.tabs.allSatisfy { !$0.hasWebView })
        #expect(contentBlockerPrepared == 0)

        // Showing the Browser prepares content blocking and hydrates only the active tab on demand.
        browserVisible = true
        registry.globalBrowserVisibilityDidChange()
        #expect(contentBlockerPrepared == 1)
        #expect(global.activeTab.hasWebView)
        #expect(!global.activeTab.isUnloaded)
        if let wait = global.activeTab.extensionWait { await wait.value }
        #expect(global.activeTab.deferredURL == nil)
        #expect(global.activeTab.webView.isLoading
            || global.activeTab.webView.url?.absoluteString == "https://example.org/three")

        let background = global.tabs.filter { $0.id != global.activeTabID }
        #expect(background.count == 2)
        #expect(background.allSatisfy { !$0.hasWebView })
    }

    @Test func showingARestoredTabLoadsItsSavedURL() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        await saveThreeTabs(to: file, settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        registry.restore()
        defer { registry.stop() }

        let tab = try #require(global.tabs.first { $0.currentURLString == "https://example.org/one" })
        #expect(!tab.hasWebView)
        global.selectTab(tab.id)
        // What the pane does when it shows the active tab.
        let view = global.webView
        #expect(tab.hasWebView)
        #expect(tab.deferredURL == nil)
        #expect(view.isLoading || view.url?.absoluteString == "https://example.org/one")
        #expect(tab.currentURLString == "https://example.org/one")
    }

    @Test func savingKeepsUnhydratedTabURLs() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        await saveThreeTabs(to: file, settings: settings)
        let expected: Set = ["https://example.org/one", "https://example.org/two", "https://example.org/three"]
        do {
            let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
            defer { global.teardown() }
            let registry = PCodeBrowserRegistry(file: file)
            registry.sync(global: global, sessions: [])
            registry.restore()
            #expect(global.tabs.filter(\.hasWebView).count == 1)
            await settle()
            // Shutdown order: save first, then tear down.
            registry.stop()
        }
        let saved = try String(contentsOf: file, encoding: .utf8)
        for url in expected { #expect(saved.contains(url.replacingOccurrences(of: "/", with: "\\/"))) }
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        registry.restore()
        defer { registry.stop() }
        #expect(Set(registry.entries.map(\.url)) == expected)
    }

    @Test func agentActionOnRestoredTabHydratesIt() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let url = try #require(URL(string: "about:blank#restored"))
        tab.openDeferred(url)
        #expect(!tab.hasWebView)
        #expect(tab.currentURLString == url.absoluteString)
        _ = await tab.performAgentAction("console_logs", params: [:])
        #expect(tab.hasWebView)
        #expect(tab.deferredURL == nil)

        let other = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { other.teardown() }
        other.openDeferred(url)
        other.open(try #require(URL(string: "about:blank#picked")))
        #expect(other.deferredURL == nil)
        #expect(other.hasWebView)
    }

    @Test func registryEntryURLReflectsFailedNavigationAddress() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])

        let tab = global.newTab()
        let failedURL = try #require(URL(string: "http://unreachable.invalid/fail"))
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: failedURL,
                NSLocalizedDescriptionKey: "Host not found.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error)
        registry.refresh()

        let entry = try #require(registry.entries.first { $0.id == tab.id })
        #expect(entry.url == failedURL.absoluteString)
        #expect(entry.title == "unreachable.invalid")
    }

    @Test func coldLaunchDirectOpenPathsPrepareContentBlockerBeforeLoading() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }

        let registry = PCodeBrowserRegistry(file: nil, isGlobalBrowserVisible: { false })
        var prepareTabCounts: [Int] = []
        registry.prepareContentBlocker = {
            prepareTabCounts.append(global.tabs.count)
        }
        registry.sync(global: global, sessions: [])
        defer { registry.stop() }

        // Seed a favorite, a dormant pinned tab, and an archived tab while Browser stays hidden.
        let favURL = try #require(URL(string: "https://example.org/fav"))
        let favorite = try #require(registry.addFavorite(url: favURL, profileID: PCodeBrowserProfile.defaultID))

        let pinnedTab = global.newTab()
        pinnedTab.currentURLString = "https://example.org/pinned"
        await settle()
        registry.togglePin(pinnedTab.id)
        global.closeTab(pinnedTab.id)
        await settle()
        let dormantID = try #require(registry.dormant.first?.id)

        let toArchive = global.newTab()
        toArchive.currentURLString = "https://example.org/archived"
        await settle()
        #expect(registry.archive([toArchive.id]) == 1)
        let archivedID = try #require(registry.archive.first?.id)

        // Reset spy after seeding so we measure only the cold-launch direct-open calls.
        prepareTabCounts.removeAll()
        #expect(settings.contentBlocking.enabled)

        // 1. openExternalLink
        let extURL = try #require(URL(string: "https://example.org/ext"))
        let beforeExternal = global.tabs.count
        let extTab = try #require(registry.openExternalLink(extURL, profileID: PCodeBrowserProfile.defaultID))
        #expect(prepareTabCounts == [beforeExternal])
        #expect(extTab.hasWebView)

        // 2. open(favorite:)
        let beforeFavorite = global.tabs.count
        let favEntry = try #require(registry.open(favorite: favorite.id))
        #expect(prepareTabCounts == [beforeExternal, beforeFavorite])
        #expect(favEntry.tab.hasWebView)

        // 3. reopen (dormant pinned tab)
        let beforeReopen = global.tabs.count
        let reopenedTab = try #require(registry.reopen(dormantID))
        #expect(prepareTabCounts == [beforeExternal, beforeFavorite, beforeReopen])
        #expect(reopenedTab.hasWebView)

        // 4. restoreArchived
        let beforeRestore = global.tabs.count
        let restoredTab = try #require(registry.restoreArchived(archivedID))
        #expect(prepareTabCounts == [beforeExternal, beforeFavorite, beforeReopen, beforeRestore])
        #expect(restoredTab.hasWebView)

        // Invalid / rejected calls do not spuriously trigger preparation.
        let countBeforeInvalid = prepareTabCounts.count
        let fileURL = try #require(URL(string: "file:///tmp/x.html"))
        #expect(registry.openExternalLink(fileURL, profileID: PCodeBrowserProfile.defaultID) == nil)
        #expect(registry.open(favorite: UUID()) == nil)
        #expect(registry.reopen(UUID()) == nil)
        #expect(registry.restoreArchived(UUID()) == nil)
        #expect(prepareTabCounts.count == countBeforeInvalid)

        // When content blocking is disabled, none of the direct-open paths invoke `prepareContentBlocker`.
        settings.setContentBlockingEnabled(false)
        let fav2URL = try #require(URL(string: "https://example.org/fav2"))
        let fav2 = try #require(registry.addFavorite(url: fav2URL, profileID: PCodeBrowserProfile.defaultID))
        let pin2 = global.newTab()
        pin2.currentURLString = "https://example.org/pinned2"
        await settle()
        registry.togglePin(pin2.id)
        global.closeTab(pin2.id)
        await settle()
        let dormant2ID = try #require(registry.dormant.first?.id)
        let arch2 = global.newTab()
        arch2.currentURLString = "https://example.org/archived2"
        await settle()
        #expect(registry.archive([arch2.id]) == 1)
        let archived2ID = try #require(registry.archive.first?.id)

        prepareTabCounts.removeAll()
        let ext2URL = try #require(URL(string: "https://example.org/ext2"))
        #expect(registry.openExternalLink(ext2URL, profileID: PCodeBrowserProfile.defaultID) != nil)
        #expect(registry.open(favorite: fav2.id) != nil)
        #expect(registry.reopen(dormant2ID) != nil)
        #expect(registry.restoreArchived(archived2ID) != nil)
        #expect(prepareTabCounts.isEmpty)
    }
}
