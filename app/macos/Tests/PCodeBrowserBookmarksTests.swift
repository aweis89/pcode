import Foundation
import Testing
import WebKit
@testable import Ghostty

// MARK: - Audio

@MainActor
struct PCodeBrowserAudioTests {
    @Test func muteTogglesOnlyTheAudioBit() {
        // Capture bits (camera 2, screen 4) survive a mute toggle.
        #expect(PCodeBrowserAudio.mutedState(current: 0, muted: true) == 1)
        #expect(PCodeBrowserAudio.mutedState(current: 1, muted: false) == 0)
        #expect(PCodeBrowserAudio.mutedState(current: 6, muted: true) == 7)
        #expect(PCodeBrowserAudio.mutedState(current: 7, muted: false) == 6)
        #expect(PCodeBrowserAudio.mutedState(current: 1, muted: true) == 1)
        #expect(PCodeBrowserAudio.isAudioMuted(3))
        #expect(!PCodeBrowserAudio.isAudioMuted(2))
    }

    @Test func indicatorShowsWhilePlayingOrMuted() {
        #expect(PCodeBrowserAudio.indicatorSymbol(playing: false, muted: false) == nil)
        #expect(PCodeBrowserAudio.indicatorSymbol(playing: true, muted: false) == "speaker.wave.2.fill")
        #expect(PCodeBrowserAudio.indicatorSymbol(playing: true, muted: true) == "speaker.slash.fill")
        #expect(PCodeBrowserAudio.indicatorSymbol(playing: false, muted: true) == "speaker.slash.fill")
        #expect(PCodeBrowserAudio.toggleTitle(muted: false) == "Mute Tab")
        #expect(PCodeBrowserAudio.toggleTitle(muted: true) == "Unmute Tab")
    }

    @Test func thisWebKitHasThePrivateAudioAPI() {
        let view = WKWebView(frame: .zero)
        #expect(PCodeBrowserAudio.canObservePlayingAudio(view))
        #expect(!PCodeBrowserAudio.isPlayingAudio(view))
        #expect(PCodeBrowserAudio.setPageMuted(view, muted: true))
        #expect(PCodeBrowserAudio.mediaMutedState(view).map(PCodeBrowserAudio.isAudioMuted) == true)
        #expect(PCodeBrowserAudio.setPageMuted(view, muted: false))
        #expect(PCodeBrowserAudio.mediaMutedState(view).map(PCodeBrowserAudio.isAudioMuted) == false)
    }

    @Test func aTabRemembersItsMuteAcrossItsWebView() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { store.teardown() }
        let tab = store.newTab()
        tab.setAudioMuted(true)
        #expect(tab.isAudioMuted)
        let view = tab.webView
        #expect(PCodeBrowserAudio.mediaMutedState(view).map(PCodeBrowserAudio.isAudioMuted) == true)
        tab.toggleAudioMuted()
        #expect(!tab.isAudioMuted)
        #expect(PCodeBrowserAudio.mediaMutedState(view).map(PCodeBrowserAudio.isAudioMuted) == false)
        #expect(!tab.isPlayingAudio)
    }
}

// MARK: - History timeline

struct PCodeBrowserHistoryTimelineTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    private let locale = Locale(identifier: "en_US")

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func entry(_ url: String, _ title: String, _ visit: Date) -> PCodeBrowserHistoryEntry {
        PCodeBrowserHistoryEntry(url: url, title: title, lastVisit: visit, visitCount: 1)
    }

    @Test func groupsByDayNewestFirstWithFriendlyTitles() {
        let now = date(2026, 12, 14, 15)
        let entries = [
            entry("https://a.com/", "A", date(2026, 12, 14, 9)),
            entry("https://b.com/", "B", date(2026, 12, 14, 14)),
            entry("https://c.com/", "C", date(2026, 12, 13, 23)),
            entry("https://d.com/", "D", date(2026, 12, 8, 10)),
            entry("https://e.com/", "E", date(2025, 11, 2, 10)),
        ]
        let days = PCodeBrowserHistoryTimeline.days(entries, now: now, calendar: calendar, locale: locale)
        #expect(days.map(\.title) == ["Today", "Yesterday", "Tuesday, December 8", "Sunday, November 2, 2025"])
        #expect(days[0].entries.map(\.title) == ["B", "A"])
        #expect(days.flatMap(\.entries).count == 5)
        #expect(days[0].start == calendar.startOfDay(for: now))
    }

    @Test func searchMatchesTitleAndAddressWithEveryTerm() {
        let now = date(2026, 12, 14)
        let entries = [
            entry("https://www.swift.org/documentation/", "Documentation", now),
            entry("https://github.com/apple/swift", "Apple Swift", now),
            entry("https://news.example.com/", "", now),
        ]
        func titles(_ query: String) -> [String] {
            PCodeBrowserHistoryTimeline.days(entries, query: query, now: now, calendar: calendar, locale: locale)
                .flatMap(\.entries).map(\.url)
        }
        #expect(titles("swift").count == 2)
        #expect(titles("swift docu") == ["https://www.swift.org/documentation/"])
        #expect(titles("NEWS") == ["https://news.example.com/"])
        #expect(titles("https").isEmpty) // the scheme isn't part of what's matched
        #expect(titles("nothing").isEmpty)
        #expect(PCodeBrowserHistoryTimeline.displayTitle(entries[2]) == "news.example.com/")
        #expect(PCodeBrowserHistoryTimeline.host("https://www.swift.org/documentation/") == "swift.org")
    }

    @MainActor
    @Test func removingEntriesForgetsThemAndNotifies() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = PCodeBrowserHistory(directory: directory, saveDelay: 60)
        let profile = UUID()
        history.record(url: URL(string: "https://a.com/")!, title: "A", profileID: profile)
        history.record(url: URL(string: "https://b.com/")!, title: "B", profileID: profile)
        var notified = 0
        let observer = NotificationCenter.default.addObserver(
            forName: PCodeBrowserHistory.didChangeNotification, object: history, queue: nil) { _ in notified += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        history.remove(urls: ["https://a.com/"], profileID: profile)
        #expect(history.entries(profileID: profile).map(\.url) == ["https://b.com/"])
        #expect(notified == 1)
        history.remove(urls: ["https://missing.com/"], profileID: profile)
        #expect(notified == 1)
        history.clear(profileID: profile)
        #expect(history.entries(profileID: profile).isEmpty)
        #expect(notified == 2)
    }
}

// MARK: - Bookmarks

struct PCodeBrowserBookmarkTests {
    typealias Mark = PCodeBrowserBookmark

    @Test func parsesChromiumBookmarksWithFolders() throws {
        let json = """
        {"roots": {
          "bookmark_bar": {"name": "Bookmarks bar", "type": "folder", "children": [
            {"type": "url", "name": "Swift", "url": "https://swift.org/"},
            {"type": "folder", "name": "Work", "children": [
              {"type": "url", "name": "CI", "url": "https://ci.example.com/"},
              {"type": "url", "name": "Settings", "url": "chrome://settings"}
            ]}
          ]},
          "other": {"name": "Other bookmarks", "type": "folder", "children": [
            {"type": "url", "name": "News", "url": "http://news.example.com/"}
          ]},
          "synced": {"name": "Mobile bookmarks", "type": "folder", "children": []}
        }, "version": 1}
        """
        let marks = try PCodeBrowserBookmarkParser.chromium(Data(json.utf8))
        #expect(marks == [
            Mark(title: "Swift", url: "https://swift.org/", folderPath: ["Bookmarks bar"]),
            Mark(title: "CI", url: "https://ci.example.com/", folderPath: ["Bookmarks bar", "Work"]),
            Mark(title: "News", url: "http://news.example.com/", folderPath: ["Other bookmarks"]),
        ])
        #expect(marks[1].folderName == "Bookmarks bar / Work")
        #expect(throws: PCodeBrowserBookmarkError.unrecognized("Chrome")) {
            try PCodeBrowserBookmarkParser.chromium(Data("{}".utf8))
        }
        let names = PCodeBrowserBookmarkParser.chromiumProfileNames(localState: Data("""
        {"profile": {"info_cache": {"Default": {"name": "Personal"}, "Profile 1": {"name": "Work"}}}}
        """.utf8))
        #expect(names == ["Default": "Personal", "Profile 1": "Work"])
    }

    @Test func parsesSafariPlistSkippingTheReadingList() throws {
        let plist: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList", "Title": "",
            "Children": [
                ["WebBookmarkType": "WebBookmarkTypeProxy", "Title": "History"],
                ["WebBookmarkType": "WebBookmarkTypeList", "Title": "BookmarksBar", "Children": [
                    ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://apple.com/",
                     "URIDictionary": ["title": "Apple"]],
                    ["WebBookmarkType": "WebBookmarkTypeList", "Title": "Dev", "Children": [
                        ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://developer.apple.com/",
                         "URIDictionary": ["title": "Developer"]],
                    ]],
                ]],
                ["WebBookmarkType": "WebBookmarkTypeList", "Title": "BookmarksMenu", "Children": [
                    ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "javascript:alert(1)",
                     "URIDictionary": ["title": "Bookmarklet"]],
                ]],
                ["WebBookmarkType": "WebBookmarkTypeList", "Title": "com.apple.ReadingList", "Children": [
                    ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://later.example.com/",
                     "URIDictionary": ["title": "Later"]],
                ]],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        #expect(try PCodeBrowserBookmarkParser.safari(data) == [
            Mark(title: "Apple", url: "https://apple.com/", folderPath: ["Favourites Bar"]),
            Mark(title: "Developer", url: "https://developer.apple.com/", folderPath: ["Favourites Bar", "Dev"]),
        ])
        #expect(throws: PCodeBrowserBookmarkError.unrecognized("Safari")) {
            try PCodeBrowserBookmarkParser.safari(Data("not a plist".utf8))
        }
    }

    @Test func parsesArcFavouritesAndPinnedTabs() throws {
        let json = """
        {"sidebar": {"containers": [
          {"global": {}},
          {
            "topAppsContainerIDs": [{"default": true}, "top"],
            "spaces": ["s1", {"id": "s1", "title": "Work", "containerIDs": ["unpinned", "u1", "pinned", "p1"]}],
            "items": [
              "top", {"id": "top", "childrenIds": ["f1"], "data": {"itemContainer": {}}},
              "f1", {"id": "f1", "parentID": "top", "childrenIds": [],
                     "data": {"tab": {"savedURL": "https://mail.example.com/", "savedTitle": "Inbox (3)"}}},
              "p1", {"id": "p1", "childrenIds": ["t1", "l1"], "data": {"itemContainer": {}}},
              "t1", {"id": "t1", "childrenIds": [], "title": "Docs",
                     "data": {"tab": {"savedURL": "https://docs.example.com/", "savedTitle": "Docs Home"}}},
              "l1", {"id": "l1", "childrenIds": ["t2"], "title": "Tools", "data": {"list": {}}},
              "t2", {"id": "t2", "childrenIds": [], "title": null,
                     "data": {"tab": {"savedURL": "https://tools.example.com/", "savedTitle": "Tools"}}},
              "u1", {"id": "u1", "childrenIds": ["t3"], "data": {"itemContainer": {}}},
              "t3", {"id": "t3", "childrenIds": [],
                     "data": {"tab": {"savedURL": "https://unpinned.example.com/", "savedTitle": "Gone"}}}
            ]
          }
        ]}}
        """
        let imported = try PCodeBrowserBookmarkParser.arc(Data(json.utf8))
        #expect(imported.favorites == [Mark(title: "Inbox (3)", url: "https://mail.example.com/")])
        #expect(imported.bookmarks == [
            Mark(title: "Docs", url: "https://docs.example.com/", folderPath: ["Work"]),
            Mark(title: "Tools", url: "https://tools.example.com/", folderPath: ["Work", "Tools"]),
        ])
        #expect(throws: PCodeBrowserBookmarkError.unrecognized("Arc")) {
            try PCodeBrowserBookmarkParser.arc(Data(#"{"sidebar": {}}"#.utf8))
        }
    }

    @Test func arcParserHandlesCyclicAndDAGItemsWithoutExponentialBlowup() throws {
        // 40-level diamond DAG where each node points to the next twice (would be 2^40 without visited set).
        var items: [Any] = []
        for i in 0..<40 {
            let id = "n\(i)"
            let next = "n\(i + 1)"
            items.append(id)
            items.append(["id": id, "childrenIds": [next, next], "data": ["list": [:]]])
        }
        items.append("n40")
        items.append(["id": "n40", "childrenIds": ["n0"], "data": ["tab": ["savedURL": "https://dag.example.com/", "savedTitle": "Leaf"]]])
        let payload: [String: Any] = [
            "sidebar": [
                "containers": [
                    [
                        "topAppsContainerIDs": ["n0"],
                        "items": items,
                        "spaces": [],
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let imported = try PCodeBrowserBookmarkParser.arc(data)
        #expect(imported.favorites == [Mark(title: "Leaf", url: "https://dag.example.com/")])
    }

    @Test func netscapeHTMLHandlesCommentsQuotedAngleBracketsAndDataHref() {
        let html = """
        <DL><p>
            <!-- <DT><H3>Commented Folder</H3><DL><p> -->
            <DT><H3>Real</H3>
            <DL><p>
                <DT><A ICON="data:image/svg+xml,<svg><rect/></svg>" DATA-HREF="https://wrong.example.com/" HREF="https://right.example.com/">Right</A>
            </DL><p>
        </DL><p>
        """
        #expect(PCodeBrowserBookmarkParser.netscapeHTML(html) == [
            Mark(title: "Right", url: "https://right.example.com/", folderPath: ["Real"]),
        ])
        #expect(!PCodeBrowserBookmarkParser.isWebURL("https:///nohost"))
    }

    @Test func parsesNetscapeHTMLFromBrowserExports() {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
            <DL><p>
                <DT><A HREF="https://example.com/?a=1&amp;b=2" ADD_DATE="1">Tom &amp; Jerry&#39;s &lt;site&gt;</A>
                <DT><H3>Empty</H3>
                <DL><p>
                </DL><p>
                <DT><H3>Nested</H3>
                <DL><p>
                    <DT><a href='http://nested.example.com/'>Nested &#x263A;</a>
                </DL><p>
                <DT><A HREF="place:sort=8">Recent</A>
            </DL><p>
            <DT><A HREF="https://root.example.com/">Root</A>
        </DL><p>
        """
        #expect(PCodeBrowserBookmarkParser.netscapeHTML(html) == [
            Mark(title: "Tom & Jerry's <site>", url: "https://example.com/?a=1&b=2", folderPath: ["Bookmarks bar"]),
            Mark(title: "Nested \u{263A}", url: "http://nested.example.com/", folderPath: ["Bookmarks bar", "Nested"]),
            Mark(title: "Root", url: "https://root.example.com/", folderPath: []),
        ])
        #expect(PCodeBrowserBookmarkParser.netscapeHTML("no bookmarks here").isEmpty)
    }

    @MainActor
    @Test func libraryExportOmitsProjectAndProfileMetadata() {
        let registry = PCodeBrowserRegistry(file: nil)
        let profile = PCodeBrowserProfile.defaultID
        registry.saveBookmark(url: URL(string: "https://example.org/?access_token=hidden")!, title: "A & B",
                              profileID: profile, projectPath: "/private/local-project", folder: "Reading")
        let html = PCodeBrowserBookmarkExporter.html(registry.exportableBookmarks())
        #expect(!html.contains("local-project"))
        #expect(!html.contains(profile.uuidString))
        #expect(!html.contains("hidden"))
        #expect(PCodeBrowserBookmarkParser.netscapeHTML(html) == [
            Mark(title: "A & B", url: "https://example.org/", folderPath: ["Bookmarks", "Reading"]),
        ])
    }

    @Test func exportEscapesAndRoundTrips() {
        let marks = [
            Mark(title: "Fav \"one\"", url: "https://a.example.com/?x=1&y=<2>", folderPath: ["Favourites"]),
            Mark(title: "Tom & Jerry's", url: "https://b.example.com/", folderPath: ["Work", "Team <A>"]),
            Mark(title: "Loose", url: "https://c.example.com/", folderPath: ["Work"]),
            Mark(title: "", url: "https://d.example.com/"),
        ]
        let html = PCodeBrowserBookmarkExporter.html(marks)
        #expect(html.hasPrefix("<!DOCTYPE NETSCAPE-Bookmark-file-1>"))
        #expect(html.contains("<A HREF=\"https://a.example.com/?x=1&amp;y=&lt;2&gt;\">Fav &quot;one&quot;</A>"))
        #expect(html.contains("<DT><H3>Team &lt;A&gt;</H3>"))
        #expect(html.contains("Tom &amp; Jerry&#39;s"))
        #expect(!html.contains("Jerry's"))
        // One "Work" folder holds both its subfolder and its loose bookmark.
        #expect(html.components(separatedBy: "<H3>Work</H3>").count == 2)
        var expected = marks
        expected[3].title = "https://d.example.com/"
        #expect(PCodeBrowserBookmarkParser.netscapeHTML(html) == expected)
        #expect(PCodeBrowserBookmarkExporter.escape("<a href=\"x\">&'") == "&lt;a href=&quot;x&quot;&gt;&amp;&#39;")
    }

    @Test func dedupeSkipsExistingAndRepeatedURLs() {
        let imported = PCodeBrowserBookmarkImport(
            bookmarks: [
                Mark(title: "A", url: "https://a.example.com/#top"),
                Mark(title: "A again", url: "https://a.example.com/"),
                Mark(title: "Pinned", url: "https://pinned.example.com/"),
                Mark(title: "Fav", url: "https://fav.example.com/"),
                Mark(title: "Token", url: "https://b.example.com/?token=secret"),
                Mark(title: "No host", url: "https:///nohost"),
            ],
            favorites: [Mark(title: "Fav", url: "https://fav.example.com/"), Mark(title: "New", url: "https://new.example.com/")])
        let result = PCodeBrowserBookmarkDedupe.newItems(
            imported, existingPinned: ["https://pinned.example.com/"], existingFavorites: [])
        #expect(result.favorites.map(\.url) == ["https://fav.example.com/", "https://new.example.com/"])
        #expect(result.bookmarks.map(\.url) == ["https://a.example.com/", "https://b.example.com/"])
        // "A again", "Pinned", "Fav" (in bookmarks) are duplicates; hostless URL is skipped, not a duplicate.
        #expect(result.duplicates == 3)
    }

    @Test func detectsInstalledBrowsersUnderAHome() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-bookmarks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        for dir in ["Default", "Profile 1", "System Profile"] {
            let folder = chrome.appendingPathComponent(dir)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: folder.appendingPathComponent("Bookmarks"))
        }
        try Data(#"{"profile": {"info_cache": {"Default": {"name": "Me"}}}}"#.utf8)
            .write(to: chrome.appendingPathComponent("Local State"))
        let brave = home.appendingPathComponent("Library/Application Support/BraveSoftware/Brave-Browser/Default")
        try FileManager.default.createDirectory(at: brave, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: brave.appendingPathComponent("Bookmarks"))
        let arc = home.appendingPathComponent("Library/Application Support/Arc")
        try FileManager.default.createDirectory(at: arc, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: arc.appendingPathComponent("StorableSidebar.json"))

        let found = PCodeBrowserBookmarkLocation.detected(home: home)
        #expect(found.map(\.displayName) == ["Chrome (Me)", "Chrome (Profile 1)", "Brave", "Arc"])
    }

    @MainActor
    @Test func importFilesBookmarksAsPinnedTabsInAnImportedSpace() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let profile = PCodeBrowserProfile.defaultID
        registry.addFavorite(url: URL(string: "https://fav.example.com/")!, profileID: profile)
        let homeSpace = registry.activeSpaceID

        let imported = PCodeBrowserBookmarkImport(
            bookmarks: [
                Mark(title: "First", url: "https://one.example.com/", folderPath: ["Bar"]),
                Mark(title: "Second", url: "https://two.example.com/", folderPath: ["Bar", "Work"]),
                Mark(title: "Fav dup", url: "https://fav.example.com/"),
            ],
            favorites: [Mark(title: "Mail", url: "https://mail.example.com/")])
        let summary = registry.importBookmarks(imported, sourceName: "Arc", profileID: profile)
        #expect(summary == .init(pinned: 2, favorites: 1, duplicates: 1, spaceName: "Imported from Arc"))
        let space = try #require(registry.spaces.first { $0.name == "Imported from Arc" })
        #expect(registry.activeSpaceID == space.id)
        #expect(space.id != homeSpace)
        let pins = PCodeBrowserPinnedItem.merge([], registry.dormant.filter { $0.spaceID == space.id })
        let titles = pins.map { item -> String in
            if case .dormant(let tab) = item { return tab.title }
            return ""
        }
        #expect(titles == ["First", "Second"])
        #expect(registry.dormant.first { $0.title == "Second" }?.folder == "Bar / Work")
        #expect(registry.allFavorites.map(\.title) == ["fav.example.com", "Mail"])
        // Imported favourites are shared, like the source browser's; the one added in
        // Personal stays there while the imported space is active.
        #expect(registry.favorites.map(\.title) == ["Mail"])

        // Importing again adds nothing and reuses the space.
        let again = registry.importBookmarks(imported, sourceName: "Arc", profileID: profile)
        #expect(again.pinned == 0 && again.favorites == 0 && again.duplicates == 4)
        #expect(registry.spaces.filter { $0.name == "Imported from Arc" }.count == 1)

        // Export lists favourites, then each space's pins in sidebar order.
        let exported = registry.exportableBookmarks()
        #expect(exported.map(\.url) == [
            "https://fav.example.com/", "https://mail.example.com/",
            "https://one.example.com/", "https://two.example.com/",
        ])
        #expect(exported[3].folderPath == ["Imported from Arc", "Bar / Work"])
        #expect(exported[0].folderPath == ["Favourites"])
    }
}

// MARK: - Palette commands

struct PCodeBrowserPaletteCommandTests {
    @Test func commandsListOnlyWhenTheirWordsAreTyped() {
        let engine = PCodeBrowserSearchEngine()
        let commands: [PCodeBrowserPalette.Command] = [.toggleMute(muted: false), .showHistory, .exportBookmarks]
        let mute = PCodeBrowserPalette(query: "mute", mode: .all, tabs: [], history: [], engine: engine, commands: commands)
        #expect(mute.items.first == .command(.toggleMute(muted: false)))
        #expect(mute.action([]) == .command(.toggleMute(muted: false)))
        #expect(mute.returnHintLabel == "Run")

        let history = PCodeBrowserPalette(query: "hist", mode: .all, tabs: [], history: [], engine: engine, commands: commands)
        #expect(history.items.contains(.command(.showHistory)))
        #expect(!history.items.contains(.command(.exportBookmarks)))

        let sound = PCodeBrowserPalette(query: "sound", mode: .all, tabs: [], history: [], engine: engine, commands: commands)
        #expect(sound.items.contains(.command(.toggleMute(muted: false))))

        let empty = PCodeBrowserPalette(query: "", mode: .all, tabs: [], history: [], engine: engine, commands: commands)
        #expect(!empty.items.contains { if case .command = $0 { return true } else { return false } })
        let tabs = PCodeBrowserPalette(query: "mute", mode: .tabs, tabs: [], history: [], engine: engine, commands: commands)
        #expect(!tabs.items.contains { if case .command = $0 { return true } else { return false } })
    }
}
