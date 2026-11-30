import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// The address bar's submit (URL vs search), history recording from real page loads, and the
/// suggestion dropdown's model. Every store uses throwaway settings and a temp history.
struct PCodeBrowserAddressBarTests {
    // MARK: - Submit

    @Test @MainActor
    func submitLoadsURLsAndSearchesEverythingElse() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/docs": "<title>Docs</title><h1>Docs</h1>",
            "/search": "<title>Results</title><h1>Results</h1>",
        ])
        defer { server.stop() }
        let (store, settings, _) = PCodeBrowserProfileTrustTests.makeStore()
        settings.setSearchEngine(PCodeBrowserSearchEngine(
            preset: .custom, customTemplate: "http://127.0.0.1:\(server.port)/search?q=%s"))
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        // A host:port names a URL and loads over http.
        let opened = tab.loadAddressBar("localhost:\(server.port)/docs")
        #expect(opened?.absoluteString == "http://localhost:\(server.port)/docs")
        try await waitForTitle(tab, "Docs")

        // Words search with the configured engine (not `normalizeURL`'s https://swift testing).
        tab.addressBarText = "swift testing"
        let searched = tab.loadAddressBar()
        #expect(searched?.absoluteString == "http://127.0.0.1:\(server.port)/search?q=swift%20testing")
        try await waitForTitle(tab, "Results")
        #expect(tab.currentURLString == searched?.absoluteString)

        #expect(tab.loadAddressBar("   ") == nil)
    }

    @Test @MainActor
    func agentNavigateUsesNormalizeURLAndIsRecorded() async throws {
        let server = try await LocalHTTPServer(pages: ["/agent": "<title>Agent page</title>"])
        defer { server.stop() }
        let (store, settings, _) = PCodeBrowserProfileTrustTests.makeStore()
        settings.setSearchEngine(PCodeBrowserSearchEngine(
            preset: .custom, customTemplate: "http://127.0.0.1:\(server.port)/search?q=%s"))
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let result = await store.performRPCAction("navigate", params: ["url": "localhost:\(server.port)/agent"])
        #expect(result["ok"] as? Bool == true)
        #expect(tab.currentURLString == "http://localhost:\(server.port)/agent")
        // Agent visits are history too.
        try await waitForTitle(tab, "Agent page")
        let entry = try #require(store.history.entries(profileID: tab.historyProfileID).first)
        #expect(entry.url == "http://localhost:\(server.port)/agent")
        #expect(entry.title == "Agent page")
    }

    // MARK: - History recording

    @Test @MainActor
    func committedPagesAreRecordedWithTitlesAndVisitCounts() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/a": "<title>Page A</title><a href=\"#below\">jump</a>",
            "/b": "<title>Page B</title>",
        ])
        defer { server.stop() }
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let profile = tab.historyProfileID
        let base = "http://localhost:\(server.port)"

        tab.loadAddressBar("\(base)/a")
        try await waitForTitle(tab, "Page A")
        tab.loadAddressBar("\(base)/b")
        try await waitForTitle(tab, "Page B")
        tab.loadAddressBar("\(base)/a")
        try await waitForTitle(tab, "Page A")
        try await settle()

        let entries = store.history.entries(profileID: profile)
        #expect(entries.map(\.url) == ["\(base)/a", "\(base)/b"])
        #expect(entries.map(\.title) == ["Page A", "Page B"])
        // The title arriving later is not a second visit.
        #expect(entries.map(\.visitCount) == [2, 1])
        // Nothing lands in another profile.
        #expect(store.history.entries(profileID: UUID()).isEmpty)
    }

    @Test @MainActor
    func titleSetAfterLoadUpdatesTheEntryWithoutAVisit() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/late": "<title>Loading</title><script>setTimeout(() => { document.title = 'Ready' }, 150)</script>",
        ])
        defer { server.stop() }
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        tab.loadAddressBar("localhost:\(server.port)/late")
        try await waitForTitle(tab, "Ready")
        try await settle()
        let entries = store.history.entries(profileID: tab.historyProfileID)
        #expect(entries.count == 1)
        #expect(entries.first?.title == "Ready")
        #expect(entries.first?.visitCount == 1)
    }

    @Test @MainActor
    func failedAndNonHTTPLoadsAreNotRecorded() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        // Nothing listens on port 1: the load fails before it commits.
        tab.loadAddressBar("http://127.0.0.1:1/nothing")
        try await waitUntil { !tab.webView.isLoading }
        try await settle()
        #expect(store.history.entries(profileID: tab.historyProfileID).isEmpty)

        tab.loadAddressBar("about:blank")
        try await waitUntil { tab.currentURLString == "about:blank" && !tab.webView.isLoading }
        try await settle()
        #expect(store.history.entries(profileID: tab.historyProfileID).isEmpty)
    }

    @Test @MainActor
    func loadHTMLStringWithHTTPBaseIsRecordedPerProfile() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let work = try #require(store.settings.addProfile(name: "Work")).id
        let tab = store.newTab(profileID: work)
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab, "<title>Dashboard</title>", base: "http://localhost/dashboard#top")
        try await waitForTitle(tab, "Dashboard")
        try await settle()

        #expect(tab.historyProfileID == work)
        let entries = store.history.entries(profileID: work)
        #expect(entries.map(\.url) == ["http://localhost/dashboard"])
        #expect(store.history.entries(profileID: PCodeBrowserProfile.defaultID).isEmpty)

        // The address bar suggests from this tab's profile only.
        let suggestions = tab.addressSuggestions(for: "dash")
        #expect(suggestions.rows.first == .history(entries[0]))
        #expect(store.activeTab === tab)
        store.selectTab(store.tabs[0].id)
        #expect(store.activeTab.addressSuggestions(for: "dash").rows.count == 1)
    }

    // MARK: - Dropdown model

    private static func entry(_ url: String, _ title: String = "") -> PCodeBrowserHistoryEntry {
        PCodeBrowserHistoryEntry(url: url, title: title, lastVisit: Date(), visitCount: 1)
    }

    @Test
    func dropdownShowsOnlyForTypedTextOtherThanTheCurrentURL() {
        typealias S = PCodeBrowserAddressSuggestions
        #expect(!S.shows(text: "", currentURL: ""))
        #expect(!S.shows(text: "   ", currentURL: "https://a.com/"))
        #expect(!S.shows(text: "https://a.com/", currentURL: "https://a.com/"))
        #expect(S.shows(text: "https://a.com/x", currentURL: "https://a.com/"))
        #expect(S.shows(text: "a", currentURL: ""))
    }

    @Test
    func rowsAreHistoryThenSearchOrOpen() throws {
        let history = (0..<12).map { Self.entry("https://site\($0).com/", "Site \($0)") }
        let search = PCodeBrowserAddressSuggestions(
            query: " site ", history: history, engine: PCodeBrowserSearchEngine(preset: .duckDuckGo))
        #expect(search.rows.count == 9)
        #expect(Array(search.rows.prefix(8)) == history.prefix(8).map(PCodeBrowserAddressSuggestions.Row.history))
        let last = try #require(search.rows.last)
        #expect(last.title == "Search DuckDuckGo for \u{201C}site\u{201D}")
        #expect(last.url?.absoluteString == "https://duckduckgo.com/?q=site")
        #expect(last.subtitle == nil)
        #expect(search.rows[0].title == "Site 0")
        #expect(search.rows[0].subtitle == "site0.com/")

        let open = PCodeBrowserAddressSuggestions(
            query: "localhost:3000", history: [], engine: PCodeBrowserSearchEngine())
        #expect(open.rows == [.open(URL(string: "http://localhost:3000")!)])
        #expect(open.rows[0].title == "Open http://localhost:3000")

        // An untitled entry shows its URL as the title.
        #expect(PCodeBrowserAddressSuggestions.Row.history(Self.entry("https://www.x.org/a")).title == "x.org/a")

        let custom = PCodeBrowserSearchEngine(preset: .custom, customTemplate: "https://search.example.org/?q=%s")
        #expect(custom.displayName == "search.example.org")
        #expect(PCodeBrowserSearchEngine(preset: .kagi).displayName == "Kagi")
    }

    @Test
    func arrowKeysHoverAndReturnSelection() {
        let history = [Self.entry("https://a.com/", "A"), Self.entry("https://b.com/", "B")]
        var model = PCodeBrowserAddressSuggestions(query: "x", history: history, engine: PCodeBrowserSearchEngine())
        #expect(model.rows.count == 3)
        // No selection: Return submits the typed text.
        #expect(model.selection == nil)
        #expect(model.returnURL == nil)

        model.moveDown()
        #expect(model.selection == 0)
        #expect(model.returnURL?.absoluteString == "https://a.com/")
        model.moveDown()
        model.moveDown()
        model.moveDown()
        #expect(model.selection == 2)
        #expect(model.returnURL?.absoluteString == "https://www.google.com/search?q=x")

        model.moveUp()
        model.moveUp()
        #expect(model.selection == 0)
        model.moveUp()
        #expect(model.selection == nil)
        model.moveUp()
        #expect(model.selection == 2)

        // Hover: entering selects; a late exit from the previous row doesn't clear it.
        model.hover(0, inside: true)
        model.hover(1, inside: true)
        model.hover(0, inside: false)
        #expect(model.selection == 1)
        model.hover(1, inside: false)
        #expect(model.selection == nil)

        model.select(7)
        #expect(model.selection == nil)
        model.select(1)
        #expect(model.selectedRow == .history(history[1]))
        model.select(nil)
        #expect(model.selection == nil)

        var empty = PCodeBrowserAddressSuggestions(query: " ", history: [], engine: PCodeBrowserSearchEngine())
        #expect(empty.rows.isEmpty)
        empty.moveDown()
        empty.moveUp()
        #expect(empty.selection == nil)
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        Issue.record("timed out waiting")
    }

    @MainActor
    private func waitForTitle(_ tab: PCodeBrowserTab, _ title: String) async throws {
        try await waitUntil { !tab.webView.isLoading && tab.webView.title == title && tab.pageTitle == title }
    }

    /// Lets queued main-actor work (delegate and KVO hops) run.
    @MainActor
    private func settle() async throws {
        try await Task.sleep(nanoseconds: 100_000_000)
    }
}
