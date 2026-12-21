import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeBrowserSpacesTests {
    private func settle() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeStore(_ settings: PCodeBrowserSettingsStore) -> PCodeInspectorBrowserStore {
        PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
    }

    private func tab(_ store: PCodeInspectorBrowserStore, _ url: String) -> PCodeBrowserTab {
        let tab = store.newTab()
        tab.currentURLString = url
        return tab
    }

    @Test func closingAPinnedTabKeepsItPinnedAndReopensItInPlace() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let pinned = tab(global, "https://example.org/docs")
        let loose = tab(global, "https://example.org/other")
        await settle()
        registry.setPinned([pinned.id], true)
        registry.rename(pinned.id, to: " Team docs ")
        #expect(registry.entries.first { $0.id == pinned.id }?.title == "Team docs")

        global.closeTab(pinned.id)
        await settle()
        #expect(!registry.entries.contains { $0.id == pinned.id })
        let closed = try #require(registry.dormant.first)
        #expect(registry.dormant.count == 1)
        #expect(closed.title == "Team docs")
        #expect(closed.url == PCodeBrowserRegistry.safeURL("https://example.org/docs"))

        let reopened = try #require(registry.reopen(closed.id))
        await settle()
        #expect(registry.dormant.isEmpty)
        let entry = try #require(registry.entries.first { $0.id == reopened.id })
        #expect(entry.pinned)
        #expect(entry.customTitle == "Team docs")
        #expect(entry.order == closed.order)

        // Clearing the name shows the page's own title again.
        registry.rename(reopened.id, to: "  ")
        #expect(registry.entries.first { $0.id == reopened.id }?.title == reopened.displayTitle)

        // An unpinned tab simply closes, and unpinning a closed pin forgets it.
        global.closeTab(loose.id)
        await settle()
        #expect(registry.dormant.isEmpty)
        global.closeTab(reopened.id)
        await settle()
        registry.forgetDormant(registry.dormant.map(\.id))
        #expect(registry.dormant.isEmpty)
    }

    @Test func autoArchiveProtectsBothSidesOfIdleSplit() async throws {
        let global = makeStore(PCodeBrowserProfileTrustTests.makeSettings())
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let left = tab(global, "https://example.org/left")
        let right = tab(global, "https://example.org/right")
        registry.globalBrowserSplitTabIDs = { [left.id, right.id] }
        await settle()
        registry.setLastActive(left.id, .distantPast)
        registry.setLastActive(right.id, .distantPast)
        #expect(global.activeTabID == right.id)
        #expect(registry.archiveInactiveTabs() == 0)
        #expect(!left.isClosed && !right.isClosed)
        registry.globalBrowserSplitTabIDs = { [] }
        #expect(registry.archiveInactiveTabs() == 1)
        #expect(left.isClosed && !right.isClosed)
    }

    @Test func autoArchiveOnlyTakesIdleTabsNobodyIsUsing() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        defer {
            global.teardown()
            session.teardown()
        }
        let registry = PCodeBrowserRegistry(file: nil)
        let sessionID = UUID()
        registry.sync(global: global, sessions: [(sessionID, { "Agent" }, session)])
        let idle = tab(global, "https://example.org/idle")
        let fresh = tab(global, "https://example.org/fresh")
        let pinned = tab(global, "https://example.org/pinned")
        let favorite = tab(global, "https://example.org/favorite")
        let waiting = tab(global, "https://example.org/waiting")
        let owned = tab(session, "https://example.org/session")
        let visible = tab(global, "https://example.org/visible")
        await settle()
        #expect(global.activeTabID == visible.id)
        let old = Date().addingTimeInterval(-13 * 3600)
        for item in [idle, pinned, favorite, waiting, owned, visible] { registry.setLastActive(item.id, old) }
        registry.setPinned([pinned.id], true)
        registry.addFavorite(from: favorite.id)
        waiting.isWaitingForHuman = true

        #expect(registry.archiveInactiveTabs() == 1)
        await settle()
        let archived = try #require(registry.archive.first)
        #expect(registry.archive.count == 1)
        #expect(archived.url == PCodeBrowserRegistry.safeURL("https://example.org/idle"))
        #expect(archived.spaceID == registry.activeSpaceID)
        let ids = Set(registry.entries.map(\.id))
        #expect(!ids.contains(idle.id))
        #expect(ids.isSuperset(of: [fresh.id, pinned.id, favorite.id, waiting.id, owned.id, visible.id]))
        // Archiving is a close, not an unload: nothing joins the closed pins.
        #expect(registry.dormant.isEmpty)

        // "Never" turns it off.
        waiting.isWaitingForHuman = false
        settings.setAutoArchive(.never)
        #expect(registry.archiveInactiveTabs() == 0)
        settings.setAutoArchive(.twelveHours)
        #expect(registry.archiveInactiveTabs() == 1)

        let restored = try #require(registry.restoreArchived(archived.id))
        await settle()
        #expect(registry.archive.count == 1)
        #expect(registry.entries.first { $0.id == restored.id }?.spaceID == registry.activeSpaceID)
        registry.removeArchived(registry.archive.map(\.id))
        #expect(registry.archive.isEmpty)
    }

    @Test func spacesKeepTheirOwnTabsAndProfile() async throws {
        guard PCodeBrowserSettingsStore.canCreateProfiles else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let first = tab(global, "https://example.org/personal")
        await settle()
        let personal = registry.activeSpaceID
        #expect(registry.spaces.map(\.name) == ["Personal"])
        #expect(registry.entries.first?.spaceID == personal)

        let space = registry.addSpace(name: " Work ", profileID: work.id)
        #expect(space.name == "Work")
        #expect(registry.activeSpaceID == space.id)
        registry.newTab(in: global, inheritingFrom: global)
        await settle()
        let made = try #require(registry.entries.first { $0.id == global.activeTabID })
        #expect(made.spaceID == space.id)
        #expect(made.tab.profileID == work.id)
        #expect(made.projectPath == nil)
        #expect(made.belongs(to: space.id) && !made.belongs(to: personal))
        #expect(registry.mostRecentTab(inSpace: personal)?.id == first.id)
        #expect(registry.adjacentSpace(1)?.id == personal)

        registry.move([first.id], toSpace: space.id)
        #expect(registry.mostRecentTab(inSpace: personal) == nil)
        registry.selectSpace(personal)
        registry.deleteSpace(space.id)
        #expect(registry.spaces.map(\.id) == [personal])
        #expect(registry.entries.allSatisfy { $0.spaceID == personal })
        // The last space stays.
        registry.deleteSpace(personal)
        #expect(registry.spaces.count == 1)
    }

    @Test func favouritesReopenTheirAddressInTheirProfile() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let source = tab(global, "https://example.org/inbox")
        await settle()
        let favorite = try #require(registry.addFavorite(from: source.id))
        #expect(favorite.url == PCodeBrowserRegistry.safeURL("https://example.org/inbox"))
        #expect(registry.tab(for: favorite.id)?.id == source.id)

        global.closeTab(source.id)
        await settle()
        #expect(registry.tab(for: favorite.id) == nil)
        #expect(registry.dormant.isEmpty)
        let reopened = try #require(registry.open(favorite: favorite.id))
        #expect(reopened.tab.historyProfileID == favorite.profileID)
        #expect(reopened.url == favorite.url)
        #expect(registry.open(favorite: favorite.id)?.id == reopened.id)

        registry.renameFavorite(favorite.id, to: "Mail")
        #expect(registry.favorites.first?.title == "Mail")
        // Removing the favourite drops its open tab back into the tab list.
        registry.removeFavorite(favorite.id)
        #expect(registry.favorites.isEmpty)
        #expect(registry.entries.first { $0.id == reopened.id }?.favoriteID == nil)
    }

    @Test func favouritesBelongToTheirSpaceUnlessShared() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let personal = registry.activeSpaceID
        let source = tab(global, "https://example.org/inbox")
        await settle()
        let mine = try #require(registry.addFavorite(from: source.id))
        #expect(mine.spaceID == personal)
        let link = try #require(URL(string: "https://example.org/read"))
        let dropped = try #require(registry.addFavorite(url: link, profileID: PCodeBrowserProfile.defaultID))
        #expect(dropped.spaceID == personal)

        let work = registry.addSpace(name: "Work")
        #expect(registry.favorites.isEmpty)
        #expect(registry.allFavorites.count == 2)
        let workFavorite = try #require(registry.addFavorite(url: link, profileID: PCodeBrowserProfile.defaultID))
        #expect(registry.favorites.map(\.id) == [workFavorite.id])

        // Sharing shows it everywhere; unsharing files it in the space you're in.
        registry.setFavoriteShared(mine.id, true)
        #expect(registry.favorites.map(\.id) == [mine.id, workFavorite.id])
        registry.setFavoriteShared(mine.id, false)
        #expect(registry.allFavorites.first { $0.id == mine.id }?.spaceID == work.id)
        registry.selectSpace(personal)
        #expect(registry.favorites.map(\.id) == [dropped.id])

        // A favourite's tab belongs to its favourite's space, not the one it opened in.
        let sourceEntry = try #require(registry.entries.first { $0.id == source.id })
        #expect(sourceEntry.spaceID == personal)
        #expect(registry.owningSpace(of: sourceEntry) == work.id)
        registry.setFavoriteShared(mine.id, true)
        #expect(registry.owningSpace(of: sourceEntry) == nil)
        registry.setFavoriteShared(mine.id, false)
        #expect(registry.owningSpace(of: sourceEntry) == personal)
        let plain = tab(global, "https://example.org/plain")
        await settle()
        let plainEntry = try #require(registry.entries.first { $0.id == plain.id })
        #expect(registry.owningSpace(of: plainEntry) == plainEntry.spaceID)

        // A deleted space's favourites move to its neighbour, like its tabs.
        registry.deleteSpace(work.id)
        #expect(Set(registry.favorites.map(\.id)) == Set([mine.id, dropped.id, workFavorite.id]))
        #expect(registry.allFavorites.allSatisfy { $0.spaceID == personal })
    }

    @Test func favouritesReorderByDraggingOntoAnotherTile() throws {
        let profile = PCodeBrowserProfile.defaultID
        let personal = PCodeSpace.personal()
        let other = UUID()
        let fav = (0..<4).map { PCodeBrowserFavorite(url: "https://example.org/\($0)", profileID: profile) }
        let hidden = PCodeBrowserFavorite(url: "https://example.org/hidden", profileID: profile, spaceID: other)
        var state = PCodeBrowserSpacesState(
            spaces: [personal, PCodeSpace(id: other, name: "Work")],
            favorites: [fav[0], hidden, fav[1], fav[2], fav[3]])
        func visible() -> [UUID] { state.favorites.filter { $0.isVisible(in: personal.id) }.map(\.id) }

        // Dragged forward it lands after the target, so the last slot is reachable.
        state.moveFavorite(fav[0].id, onto: fav[3].id)
        #expect(visible() == [fav[1].id, fav[2].id, fav[3].id, fav[0].id])
        // Dragged back it lands before the target, so the first slot is reachable.
        state.moveFavorite(fav[0].id, onto: fav[1].id)
        #expect(visible() == [fav[0].id, fav[1].id, fav[2].id, fav[3].id])
        state.moveFavorite(fav[2].id, onto: fav[1].id)
        #expect(visible() == [fav[0].id, fav[2].id, fav[1].id, fav[3].id])
        // Another space's favourite is never dropped, and self or unknown drops are no-ops.
        let before = state.favorites
        state.moveFavorite(fav[1].id, onto: fav[1].id)
        state.moveFavorite(UUID(), onto: fav[1].id)
        state.moveFavorite(fav[1].id, onto: UUID())
        #expect(state.favorites == before)
        #expect(state.favorites.count == 5 && state.favorites.contains(hidden))

        // The registry persists the new order through its spaces state.
        let registry = PCodeBrowserRegistry(file: nil)
        let urlA = try #require(URL(string: "https://a.example/"))
        let urlB = try #require(URL(string: "https://b.example/"))
        let a = try #require(registry.addFavorite(url: urlA, profileID: profile))
        let b = try #require(registry.addFavorite(url: urlB, profileID: profile))
        registry.moveFavorite(b.id, onto: a.id)
        #expect(registry.favorites.map(\.id) == [b.id, a.id])
    }

    @Test func favouritesSavedBeforeSpacesOwnedThemStayShared() throws {
        let profile = PCodeBrowserProfile.defaultID
        let space = UUID()
        let json = """
        {"spaces": [{"id": "\(space)", "name": "Personal"}],
         "favorites": [{"id": "\(UUID())", "url": "https://example.org/", "profileID": "\(profile)"},
                       {"id": "\(UUID())", "url": "https://example.org/a", "profileID": "\(profile)",
                        "spaceID": "\(UUID())"}]}
        """
        let state = try JSONDecoder().decode(PCodeBrowserSpacesState.self, from: Data(json.utf8))
        #expect(state.favorites.count == 2)
        // Old favourites and ones whose space is gone are shared rather than lost.
        #expect(state.favorites.allSatisfy { $0.isShared })
        #expect(state.favorites.allSatisfy { $0.isVisible(in: space) })
    }

    @Test func linksDroppedOnTheSidebarOpenInTheBackgroundInTheirFolder() async throws {
        #expect(PCodeBrowserTabDrag.webLink(" https://example.org/read ") == URL(string: "https://example.org/read"))
        #expect(PCodeBrowserTabDrag.webLink(PCodeBrowserTabDrag.payload([UUID()])) == nil)
        #expect(PCodeBrowserTabDrag.webLink("mailto:someone@example.org") == nil)
        #expect(PCodeBrowserTabDrag.webLink("just some words") == nil)

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let current = tab(global, "https://example.org/current")
        await settle()
        let link = try #require(URL(string: "https://example.org/read"))
        let dropped = try #require(registry.openLink(link, folder: "Reading"))
        await settle()
        #expect(global.activeTabID == current.id)
        let entry = try #require(registry.entries.first { $0.id == dropped.id })
        #expect(entry.folder == "Reading")
        #expect(entry.spaceID == registry.activeSpaceID)
        #expect(PCodeBrowserTabList(registry.entries).folders.map(\.name) == ["Reading"])
        let file = try #require(URL(string: "file:///etc/hosts"))
        #expect(registry.openLink(file) == nil)
    }

    @Test func spacesFavouritesClosedPinsNamesAndArchiveSurviveRestart() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let spacesFile = PCodeBrowserRegistry.spacesFile(for: file)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: spacesFile)
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let workID: UUID
        do {
            let registry = PCodeBrowserRegistry(file: file)
            registry.sync(global: global, sessions: [])
            let pinned = tab(global, "https://example.org/pinned")
            let favorite = tab(global, "https://example.org/favorite")
            let named = tab(global, "https://example.org/named")
            let archived = tab(global, "https://example.org/archived")
            archived.pageTitle = "Archived Docs"
            _ = tab(global, "https://example.org/last")
            await settle()
            workID = registry.addSpace(name: "Work", color: .green).id
            registry.move([named.id], toSpace: workID)
            registry.rename(named.id, to: "Named")
            registry.setPinned([pinned.id], true)
            global.closeTab(pinned.id)
            await settle()
            registry.addFavorite(from: favorite.id)
            #expect(registry.archive([archived.id]) == 1)
            await settle()
            registry.flush()
            registry.stop()
        }
        // Builds from before spaces still read the tabs file: it's still a plain array.
        #expect(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) is [[String: Any]])

        let restoredStore = makeStore(settings)
        defer { restoredStore.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: restoredStore, sessions: [])
        registry.restore()
        #expect(registry.spaces.map(\.name) == ["Personal", "Work"])
        #expect(registry.spaces.last?.color == .green)
        #expect(registry.activeSpaceID == workID)
        #expect(registry.dormant.map(\.url) == [PCodeBrowserRegistry.safeURL("https://example.org/pinned")])
        #expect(registry.dormant.first?.spaceID == registry.spaces.first?.id)
        let favorite = try #require(registry.favorites.first)
        #expect(registry.tab(for: favorite.id)?.url == favorite.url)
        let named = try #require(registry.entries.first { $0.customTitle == "Named" })
        #expect(named.spaceID == workID)
        #expect(named.title == "Named")
        #expect(registry.archive.map(\.url) == [PCodeBrowserRegistry.safeURL("https://example.org/archived")])
        #expect(registry.archive.first?.pageTitle == "Archived Docs")
        #expect(registry.archive.first?.displayTitle == "Archived Docs")
        #expect(!registry.entries.contains { $0.url.hasSuffix("/archived") })
    }

    @Test func reopeningTheBrowserDoesNotDuplicateClosedPins() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        let open = tab(global, "https://example.org/open")
        let closed = tab(global, "https://example.org/closed")
        await settle()
        registry.setPinned([open.id, closed.id], true)
        global.closeTab(closed.id)
        await settle()
        registry.stop()
        // The window closes and reopens with the same registry.
        registry.sync(global: global, sessions: [])
        registry.restore()
        await settle()
        #expect(registry.dormant.map(\.url) == [PCodeBrowserRegistry.safeURL("https://example.org/closed")])
    }

    @Test func leavingATabStartsItsIdleTime() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let other = tab(global, "https://example.org/other")
        let reading = tab(global, "https://example.org/reading")
        await settle()
        // Read for 13 hours, then switch away: that tab isn't idle yet.
        let start = Date()
        registry.now = { start.addingTimeInterval(13 * 3600) }
        registry.setLastActive(reading.id, start)
        registry.setLastActive(other.id, start)
        global.selectTab(other.id)
        await settle()
        #expect(registry.archiveInactiveTabs() == 0)
        #expect(registry.entries.contains { $0.id == reading.id })
    }

    @Test func tabFilesFromBeforeSpacesLoadIntoTheFirstSpace() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let legacy = """
        [{"profileID":"\(PCodeBrowserProfile.defaultID.uuidString)","url":"https://example.org/old",\
        "pinned":true,"folder":"Docs","order":3},
         {"profileID":"\(PCodeBrowserProfile.defaultID.uuidString)","url":"https://example.org/loose",\
        "pinned":false}]
        """
        try Data(legacy.utf8).write(to: file)
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        registry.restore()
        let entry = try #require(registry.entries.first { $0.url.hasSuffix("/old") })
        #expect(registry.entries.count == 2)
        #expect(registry.entries.allSatisfy { $0.spaceID == registry.spaces.first?.id })
        #expect(entry.pinned)
        #expect(entry.folder == "Docs")
        #expect(entry.customTitle == nil)
        #expect(registry.dormant.isEmpty)
        // A file from before auto-archive doesn't count its tabs as idle.
        #expect(registry.archiveInactiveTabs() == 0)
    }

    @Test func spacesStateDecodesLeniently() throws {
        let id = UUID()
        let json = """
        {"spaces":[{"name":"No id"},{"id":"\(id.uuidString)","name":"Work","color":"chartreuse"}],
         "activeSpaceID":"\(UUID().uuidString)","favorites":[{"url":"https://example.org"}],
         "archive":[{"nope":1}]}
        """
        let state = try JSONDecoder().decode(PCodeBrowserSpacesState.self, from: Data(json.utf8))
        #expect(state.spaces.map(\.id) == [id])
        #expect(state.spaces.first?.color == nil)
        #expect(state.activeSpaceID == id)
        #expect(state.favorites.isEmpty && state.archive.isEmpty)
        let empty = try JSONDecoder().decode(PCodeBrowserSpacesState.self, from: Data("{}".utf8))
        #expect(empty.spaces.map(\.name) == ["Personal"])
        #expect(empty.libraryBookmarks.isEmpty)
        #expect(empty.activeSpaceID == empty.spaces.first?.id)

        var full = PCodeBrowserSpacesState()
        let longTitle = "  Hello\nWorld\u{0000}\u{001B}\t" + String(repeating: "a", count: 250)
        full.archive = [PCodeBrowserArchivedTab(url: "https://example.org", profileID: PCodeBrowserProfile.defaultID,
                                                pageTitle: longTitle, archivedAt: Date())]
        let savedTitle = try #require(full.saved.archive.first?.pageTitle)
        #expect(savedTitle.hasPrefix("Hello World "))
        #expect(!savedTitle.contains("\n") && !savedTitle.contains("\u{0000}") && !savedTitle.contains("\u{001B}"))
        #expect(savedTitle.count == PCodeBrowserArchivedTab.maxTitleLength)
        #expect(PCodeBrowserArchivedTab.sanitizedTitle("  \n\t\u{0007}  ") == nil)
        #expect(PCodeBrowserArchivedTab.sanitizedTitle(nil) == nil)
    }

    @Test func autoArchiveSettingDefaultsToTwelveHoursAndRoundTrips() throws {
        let old = try JSONDecoder().decode(PCodeBrowserSettings.self, from: Data(#"{"openLinksIn":"pcode"}"#.utf8))
        #expect(old.autoArchive == .twelveHours)
        #expect(old.openLinksIn == .pcode)
        var settings = PCodeBrowserSettings()
        settings.autoArchive = .never
        let decoded = try JSONDecoder().decode(PCodeBrowserSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.autoArchive == .never)
        #expect(PCodeBrowserAutoArchive.never.interval == nil)
        let twelveHours: TimeInterval = 12 * 3600
        #expect(PCodeBrowserAutoArchive.twelveHours.interval == twelveHours)
    }

    @Test func closingPinnedOrArchivedTabsDoesNotPolluteReopenStack() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let keep = tab(global, "https://example.org/keep")
        let pinned = tab(global, "https://example.org/pinned")
        let archived = tab(global, "https://example.org/archived")
        let regular = tab(global, "https://example.org/regular")
        await settle()
        registry.setPinned([pinned.id], true)
        global.closeTab(pinned.id)
        await settle()
        #expect(registry.dormant.count == 1)
        #expect(registry.closedTabs.isEmpty)

        #expect(registry.archive([archived.id]) == 1)
        await settle()
        #expect(registry.archive.count == 1)
        #expect(registry.closedTabs.isEmpty)

        global.closeTab(regular.id)
        await settle()
        #expect(registry.closedTabs.map(\.url) == [PCodeBrowserRegistry.safeURL("https://example.org/regular")])
        _ = keep
    }

    @Test func copiedPinScrubsURLTitleEvenWhenAddressIsAlreadyClean() throws {
        let registry = PCodeBrowserRegistry(file: nil)
        let url = URL(string: "https://example.org/docs")!
        let saved = try #require(registry.saveBookmark(url: url, title: "https://example.org/docs?token=test#top",
                                                       profileID: UUID(), projectPath: nil))
        #expect(saved.title == url.absoluteString)
    }

    @Test func libraryBookmarksAreScopedAndSurviveRestart() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: PCodeBrowserRegistry.spacesFile(for: file))
        }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let profile = PCodeBrowserProfile.defaultID
        let work = try #require(settings.addProfile(name: "Work"))
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        let url = URL(string: "https://example.org/docs?access_token=hidden#anchor")!
        let project = try #require(registry.saveBookmark(url: url, title: "Docs", profileID: profile,
                                                         projectPath: "/project", folder: " Reading "))
        #expect(project.url == "https://example.org/docs")
        #expect(project.folder == "Reading")
        let again = registry.saveBookmark(url: URL(string: project.url)!, title: "Other", profileID: profile,
                                          projectPath: "/project")
        #expect(again == project)
        let shared = try #require(registry.saveBookmark(url: url, title: "Shared", profileID: profile, projectPath: nil))
        registry.saveBookmark(url: url, title: "Work", profileID: work.id, projectPath: "/project")
        #expect(registry.libraryBookmarks.count == 3)
        registry.updateBookmarks([project.id, shared.id]) { $0.tags = [" API ", "api", "", "docs"] }
        registry.updateBookmarks([project.id]) { $0.url = "javascript:void(0)" }
        #expect(registry.libraryBookmarks.map(\.tags) == [["API", "docs"], ["API", "docs"], []])
        registry.removeBookmarks([shared.id])
        registry.flush()
        registry.stop()
        settings.deleteProfile(work.id)

        let restored = PCodeBrowserRegistry(file: file)
        restored.sync(global: global, sessions: [])
        restored.restore()
        var expected = project
        expected.tags = ["API", "docs"]
        #expect(restored.libraryBookmarks == [expected])
    }

    @Test func deletedProfilePrunesClosedTabsFavoritesAndArchive() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        _ = tab(global, "https://example.org/default")
        let favTab = global.newTab(profileID: work.id)
        favTab.currentURLString = "https://work.example/fav"
        let archTab = global.newTab(profileID: work.id)
        archTab.currentURLString = "https://work.example/arch"
        let closedTab = global.newTab(profileID: work.id)
        closedTab.currentURLString = "https://work.example/closed"
        await settle()

        registry.addFavorite(from: favTab.id)
        registry.saveBookmark(url: URL(string: "https://work.example/")!, title: "Work", profileID: work.id, projectPath: nil)
        #expect(registry.libraryBookmarks.count == 1)
        #expect(registry.archive([archTab.id]) == 1)
        global.closeTab(closedTab.id)
        await settle()
        #expect(registry.favorites.count == 1)
        #expect(registry.archive.count == 1)
        #expect(registry.closedTabs.count == 1)

        settings.deleteProfile(work.id)
        await settle()
        #expect(registry.favorites.isEmpty)
        #expect(registry.archive.isEmpty)
        #expect(registry.libraryBookmarks.isEmpty)
        #expect(registry.closedTabs.isEmpty)
    }

    @Test func newTabInEmptySpaceDoesNotInheritPreviousSpaceFolderAndSidebarRowsStayInSpace() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let first = tab(global, "https://example.org/first")
        await settle()
        registry.move(first.id, toFolder: "Reading")

        // Switch to a fresh empty space while `first` is still the active tab.
        let space2 = registry.addSpace(name: "Empty")
        registry.selectSpace(space2.id)
        // Before navigator draws, undrawn sidebarRows only considers the active space.
        #expect(registry.sidebarRows.isEmpty)
        // After navigator draws empty, sidebarRows stays empty instead of falling back.
        registry.sidebarRows = []
        #expect(registry.sidebarRows.isEmpty)

        let fresh = registry.newTab(in: global, inheritingFrom: global)
        await settle()
        let entry = try #require(registry.entries.first { $0.id == fresh.id })
        #expect(entry.spaceID == space2.id)
        #expect(entry.folder == nil)
        #expect(entry.projectPath == nil)
    }

    @Test func oldRecordsWithProjectPathDecodeAndDropProjectOnSave() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let spacesFile = PCodeBrowserRegistry.spacesFile(for: file)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: spacesFile)
        }
        let workID = UUID()
        let favID = UUID()
        let archID = UUID()
        let profileID = PCodeBrowserProfile.defaultID.uuidString
        let legacySpaces = """
        {"spaces":[{"id":"\(workID.uuidString)","name":"Work","color":"green","projectPath":"/tmp/old-space"}],
         "activeSpaceID":"\(workID.uuidString)",
         "favorites":[{"id":"\(favID.uuidString)","url":"https://example.org/fav","profileID":"\(profileID)",\
        "customTitle":"Fav","projectPath":"/tmp/old-fav"}],
         "archive":[{"id":"\(archID.uuidString)","url":"https://example.org/arch","profileID":"\(profileID)",\
        "spaceID":"\(workID.uuidString)","customTitle":"Old Arch","folder":"Refs",\
        "projectPath":"/tmp/old-arch","archivedAt":1000}]}
        """
        let legacyTabs = """
        [{"profileID":"\(profileID)","url":"https://example.org/live","projectPath":"/tmp/old-tab",\
        "pinned":false,"folder":"Docs","spaceID":"\(workID.uuidString)","order":2},
         {"profileID":"\(profileID)","url":"https://example.org/pin","projectPath":"/tmp/old-pin",\
        "pinned":true,"customTitle":"Pinned","spaceID":"\(workID.uuidString)","order":1,"dormant":true}]
        """
        try Data(legacySpaces.utf8).write(to: spacesFile)
        try Data(legacyTabs.utf8).write(to: file)

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: file)
        registry.sync(global: global, sessions: [])
        registry.restore()

        #expect(registry.spaces.map(\.name) == ["Work"])
        #expect(registry.activeSpaceID == workID)
        #expect(registry.favorites.count == 1)
        #expect(registry.favorites.first?.id == favID)
        #expect(registry.favorites.first?.title == "Fav")
        #expect(registry.archive.count == 1)
        let archived = try #require(registry.archive.first)
        #expect(archived.id == archID)
        #expect(archived.displayTitle == "Old Arch")
        #expect(archived.folder == "Refs")
        #expect(!archived.matches("old-arch"))
        let live = try #require(registry.entries.first { $0.url.hasSuffix("/live") })
        #expect(live.spaceID == workID)
        #expect(live.folder == "Docs")
        #expect(live.projectPath == nil)
        let closed = try #require(registry.dormant.first)
        #expect(closed.url == PCodeBrowserRegistry.safeURL("https://example.org/pin"))
        #expect(closed.customTitle == "Pinned")
        #expect(closed.spaceID == workID)
        #expect(!closed.matches("old-pin"))

        registry.flush()
        let savedTabs = try String(contentsOf: file, encoding: .utf8)
        let savedSpaces = try String(contentsOf: spacesFile, encoding: .utf8)
        #expect(!savedTabs.contains("projectPath"))
        #expect(!savedTabs.contains("/tmp/old-"))
        #expect(!savedSpaces.contains("projectPath"))
        #expect(!savedSpaces.contains("/tmp/old-"))
        #expect(savedSpaces.contains("https:\\/\\/example.org\\/arch") || savedSpaces.contains("https://example.org/arch"))

        let reopened = try #require(registry.restoreArchived(archID))
        await settle()
        let reopenedEntry = try #require(registry.entries.first { $0.id == reopened.id })
        #expect(reopenedEntry.folder == "Refs")
        #expect(reopenedEntry.spaceID == workID)
        #expect(reopenedEntry.projectPath == nil)
    }

    @Test func sessionLinksAndExternalLinksMatchSpaceByProfile() async throws {
        guard PCodeBrowserSettingsStore.canCreateProfiles else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        settings.setDefaultProfile(work.id, forProject: "/tmp/work/repo")
        let global = makeStore(settings)
        let workSession = PCodeInspectorBrowserStore(projectPath: "/tmp/work/repo", settings: settings)
        let personalSession = PCodeInspectorBrowserStore(projectPath: "/tmp/personal/repo", settings: settings)
        defer {
            global.teardown()
            workSession.teardown()
            personalSession.teardown()
        }
        let registry = PCodeBrowserRegistry(file: nil)
        let workSessionID = UUID()
        let personalSessionID = UUID()
        registry.sync(global: global, sessions: [
            (workSessionID, { "Work session" }, workSession),
            (personalSessionID, { "Personal session" }, personalSession),
        ])
        let personalSpace = registry.activeSpaceID
        let workSpace = registry.addSpace(name: "Work", profileID: work.id)

        // Active space is Personal, but a link opened in the Work session gets Work's space.
        registry.selectSpace(personalSpace)
        let workLink = workSession.openUserLink(URL(string: "https://work.example/oauth")!)
        await settle()
        let workEntry = try #require(registry.entries.first { $0.id == workLink.id })
        #expect(workEntry.spaceID == workSpace.id)

        // When the Work space is active, a Default-profile session avoids landing in Work's space.
        registry.selectSpace(workSpace.id)
        let personalLink = personalSession.openUserLink(URL(string: "https://personal.example/docs")!)
        await settle()
        let personalEntry = try #require(registry.entries.first { $0.id == personalLink.id })
        #expect(personalEntry.spaceID == personalSpace)

        // Retiring the session keeps the tab in its matched space (not the active one).
        registry.selectSpace(personalSpace)
        workSession.retireTabs(to: global)
        registry.sync(global: global, sessions: [(personalSessionID, { "Personal session" }, personalSession)])
        await settle()
        let retired = try #require(registry.entries.first { $0.id == workLink.id })
        #expect(retired.sessionID == nil)
        #expect(retired.spaceID == workSpace.id)
        #expect(retired.belongs(to: workSpace.id) && !retired.belongs(to: personalSpace))

        // External link opens in Global Browser, switches to the matched space, and uses its profile.
        registry.selectSpace(personalSpace)
        let ext = try #require(registry.openExternalLink(
            URL(string: "https://accounts.google.com/o/oauth2/auth")!,
            profileID: work.id
        ))
        await settle()
        #expect(registry.activeSpaceID == workSpace.id)
        let extEntry = try #require(registry.entries.first { $0.id == ext.id })
        #expect(extEntry.spaceID == workSpace.id)
        #expect(extEntry.tab.profileID == work.id)
    }

    @Test func faviconLinksAreRankedAndResolved() throws {
        let base = try #require(URL(string: "https://chatgpt.com/"))
        let html = """
        <link rel="mask-icon" href="/mask.svg"><link rel="fluid-icon" href="/fluid.png">
        <link rel="icon" href="/favicon.svg" type="image/svg+xml"/>
        <link rel="apple-touch-icon" href="/touch.png" sizes="180x180"/>
        <LINK REL='shortcut icon' HREF='https://cdn.example/any.ico'>
        <link href="/favicon-48x48.png" rel="icon" type="image/png" sizes="48x48"/>
        <link rel="stylesheet" href="/site.css">
        <link data-href="/wrong.png" rel="icon" href="http://insecure.example/i.png" sizes="32x32">
        """
        let urls = PCodeBrowserFavicons.iconURLs(in: html, base: base).map(\.absoluteString)
        #expect(urls == [
            "https://chatgpt.com/favicon-48x48.png",
            "https://cdn.example/any.ico",
            "https://chatgpt.com/touch.png",
            "https://chatgpt.com/favicon.svg",
        ])
    }
}
