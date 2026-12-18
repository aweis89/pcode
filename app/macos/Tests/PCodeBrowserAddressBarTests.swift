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
    func agentNavigationsAreNotRecordedButTheUsersAre() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/agent": "<title>Agent page</title>",
            "/user": "<title>User page</title><a id=\"go\" href=\"/clicked\">Next</a>",
            "/clicked": "<title>Clicked</title><a id=\"back\" href=\"/later\">Later</a>",
            "/later": "<title>Later</title>",
        ])
        defer { server.stop() }
        let (store, settings, _) = PCodeBrowserProfileTrustTests.makeStore()
        settings.setSearchEngine(PCodeBrowserSearchEngine(
            preset: .custom, customTemplate: "http://127.0.0.1:\(server.port)/search?q=%s"))
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let base = "http://localhost:\(server.port)"
        let urls = { store.history.entries(profileID: tab.historyProfileID).map(\.url) }

        // The agent's navigate uses normalizeURL and stays out of history.
        let result = await store.performRPCAction("navigate", params: ["url": "localhost:\(server.port)/agent"])
        #expect(result["ok"] as? Bool == true)
        #expect(tab.currentURLString == "\(base)/agent")
        try await waitForTitle(tab, "Agent page")
        try await settle()
        #expect(urls().isEmpty)

        // The user's own load is recorded.
        tab.loadAddressBar("\(base)/user")
        try await waitForTitle(tab, "User page")
        try await settle()
        #expect(urls() == ["\(base)/user"])

        // A page the agent's click led to isn't.
        let ref = await PCodeBrowserProfileTrustTests.firstRef(store)
        let click = await store.performRPCAction("click", params: ["ref": ref])
        #expect(click["ok"] as? Bool == true)
        try await waitForTitle(tab, "Clicked")
        try await settle()
        #expect(urls() == ["\(base)/user"])

        // Once the agent is done, a link the user follows is recorded again.
        _ = try await tab.webView.evaluateJavaScript("document.getElementById('back').click()")
        try await waitForTitle(tab, "Later")
        try await settle()
        #expect(urls() == ["\(base)/later", "\(base)/user"])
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
        // An in-page link isn't a new document (and the fragment isn't part of the key).
        _ = try await tab.webView.evaluateJavaScript("document.querySelector('a').click()")
        try await waitUntil { tab.webView.url?.fragment == "below" }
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

    @Test
    func sensitiveQueryParametersAreNotStored() throws {
        func key(_ string: String) -> String? { PCodeBrowserHistory.key(for: URL(string: string)!) }
        #expect(key("https://app.example.com/cb?code=abc&state=xyz") == "https://app.example.com/cb?state=xyz")
        // `state` is an ordinary filter on most sites (GitHub's ?state=closed); only the code is secret.
        #expect(key("https://github.com/o/r/issues?state=closed") == "https://github.com/o/r/issues?state=closed")
        #expect(key("https://a.com/p?q=swift&Token=1&page=2&ACCESS_TOKEN=2&csrf_token=3")
            == "https://a.com/p?q=swift&page=2")
        #expect(key("https://a.com/r?id_token=1&refresh_token=2&auth=3&key=4&sig=5&signature=6") == "https://a.com/r")
        #expect(key("https://a.com/r?password=1&reset=2&reset_token=3&otp=4&session=5&magic=6&magic_link=7")
            == "https://a.com/r")
        // Other parameters (and their encoding) survive; names merely containing a secret word do.
        #expect(key("https://a.com/s?q=a%20b&keyword=x&codec=h264") == "https://a.com/s?q=a%20b&keyword=x&codec=h264")
        #expect(key("https://user:pw@a.com/x?token=1#frag") == "https://a.com/x")
        #expect(key("https://a.com/x?&q=1&&code=2") == "https://a.com/x?&q=1&")
        #expect(key("https://a.com/x?Code&q") == "https://a.com/x?q")
        #expect(key("https://a.com/x?%74oken=1&q=2") == "https://a.com/x?q=2")

        // Built the way WebKit hands them over, with characters it leaves unescaped.
        let raw = try #require(URL(dataRepresentation: Data("https://a.com/?q=a|b{c}%zz&code=x".utf8), relativeTo: nil))
        let stripped = PCodeBrowserHistory.key(for: raw)
        #expect(stripped == nil || !(stripped ?? "").contains("code="))
    }

    @Test @MainActor
    func storedEntriesMoveToTheirStrippedKeyOnLoad() throws {
        struct Entry: Codable { var url: String; var title: String; var lastVisit: Date; var visitCount: Int }
        struct File: Codable { var version = 1; var entries: [Entry] }
        let history = PCodeBrowserProfileTrustTests.makeHistory()
        let profile = UUID()
        let old = Date(timeIntervalSinceReferenceDate: 1_000)
        let new = Date(timeIntervalSinceReferenceDate: 2_000)
        let file = File(entries: [
            Entry(url: "https://a.com/cb?code=secret&next=1", title: "", lastVisit: new, visitCount: 2),
            Entry(url: "https://a.com/cb?next=1", title: "Callback", lastVisit: old, visitCount: 3),
            Entry(url: "ftp://a.com/", title: "Gone", lastVisit: old, visitCount: 1),
        ])
        try FileManager.default.createDirectory(at: history.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(file).write(to: history.fileURL(for: profile))

        let entries = history.entries(profileID: profile)
        #expect(entries.map(\.url) == ["https://a.com/cb?next=1"])
        #expect(entries.first?.visitCount == 5)
        #expect(entries.first?.lastVisit == new)
        #expect(entries.first?.title == "Callback")
        // And the file is rewritten without the secret.
        history.flush(synchronously: true)
        let saved = try String(contentsOf: history.fileURL(for: profile), encoding: .utf8)
        #expect(!saved.contains("secret"))
    }

    // MARK: - Address field

    /// The field in an off-screen window, with the tab's web view beside it (Esc and Return
    /// hand focus to the page).
    @MainActor
    private func makeField(
        _ tab: PCodeBrowserTab
    ) -> (NSWindow, NSView, PCodeBrowserAddressField.AddressTextField, PCodeBrowserAddressField.Coordinator) {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 560, width: 400, height: 30))
        let field = PCodeBrowserAddressField.AddressTextField(frame: NSRect(x: 40, y: 4, width: 300, height: 22))
        container.addSubview(field)
        window.contentView?.addSubview(container)
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 550)
        window.contentView?.addSubview(tab.webView)
        let coordinator = PCodeBrowserAddressField.Coordinator()
        coordinator.attach(field, tab: tab)
        return (window, container, field, coordinator)
    }

    @MainActor
    private func type(_ text: String, into field: NSTextField) throws {
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    @MainActor
    private func press(_ selector: Selector, _ field: NSTextField, _ coordinator: PCodeBrowserAddressField.Coordinator) throws {
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(coordinator.control(field, textView: editor, doCommandBy: selector))
    }

    @Test @MainActor
    func switchingTabsWhileEditingDropsTheEditAndShowsTheNewTab() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let first = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(first, "<title>One</title>", base: "http://localhost/one")
        let second = store.newTab()
        try await PCodeBrowserProfileTrustTests.loadAsUser(second, "<title>Two</title>", base: "http://localhost/two")
        try await settle()
        let (window, _, field, coordinator) = makeField(first)
        defer { coordinator.detach(); window.close() }
        coordinator.show(first)
        #expect(field.stringValue == "http://localhost/one")

        #expect(window.makeFirstResponder(field))
        try type("typed for one", into: field)
        #expect(first.addressBarText == "typed for one")
        #expect(coordinator.isDropdownOpen)

        // The agent (or the user) switches tabs mid-edit.
        store.selectTab(second.id)
        coordinator.show(store.activeTab)
        #expect(coordinator.tab === second)
        #expect(field.currentEditor() == nil)
        // Keys don't vanish into the detached field editor.
        #expect(!(window.firstResponder is NSText))
        #expect(field.cell?.isScrollable == false)
        #expect(field.lineBreakMode == .byTruncatingTail)
        #expect(!coordinator.isDropdownOpen)
        #expect(field.stringValue == "http://localhost/two")
        #expect(second.addressBarText == "http://localhost/two")
        try await settle()
        // The abandoned text is gone from the old tab too.
        #expect(first.addressBarText == "http://localhost/one")

        // Navigation updates for the shown tab land while the field is idle.
        second.addressBarText = "http://localhost/elsewhere"
        coordinator.show(second)
        #expect(field.stringValue == "http://localhost/elsewhere")

        // Switching straight back, before the old tab's text is reverted, shows its URL.
        #expect(window.makeFirstResponder(field))
        try type("typed for two", into: field)
        coordinator.show(first)
        coordinator.show(second)
        #expect(field.stringValue == "http://localhost/two")
        coordinator.show(first)
        #expect(field.stringValue == "http://localhost/one")
        try await settle()
        #expect(second.addressBarText == second.currentURLString)

        // Switching tabs while idle leaves each tab's text alone (a load in flight shows
        // where it's going).
        second.addressBarText = "http://localhost/loading"
        coordinator.show(second)
        coordinator.show(first)
        try await settle()
        #expect(second.addressBarText == "http://localhost/loading")
    }

    @Test @MainActor
    func clickingTheIdleFieldFocusesItWithEverythingSelected() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>One</title>", base: "http://localhost/one")
        try await settle()
        let (window, _, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        coordinator.show(tab)
        let point = field.convert(NSPoint(x: 20, y: field.bounds.midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        field.mouseDown(with: click)
        let editor = try #require(field.currentEditor())
        #expect(editor.selectedRange == NSRange(location: 0, length: (field.stringValue as NSString).length))
        #expect(field.cell?.isScrollable == true)

        // A real click: the window focuses the field, then delivers mouseDown in the same pass.
        window.makeFirstResponder(nil)
        try await settle()
        #expect(field.currentEditor() == nil)
        #expect(window.makeFirstResponder(field))
        (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 3, length: 0))
        field.mouseDown(with: click)
        let again = try #require(field.currentEditor())
        #expect(again.selectedRange == NSRange(location: 0, length: (field.stringValue as NSString).length))
    }

    @Test @MainActor
    func escapeClosesTheDropdownThenRevertsAndReturnSubmitsTheTypedText() async throws {
        let server = try await LocalHTTPServer(pages: ["/next": "<title>Next</title>"])
        defer { server.stop() }
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>Home</title>", base: "http://localhost/home")
        try await settle()
        let (window, _, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }

        // Esc once closes the dropdown and keeps the text; again reverts and leaves the field.
        #expect(window.makeFirstResponder(field))
        try type("zzz", into: field)
        #expect(coordinator.isDropdownOpen)
        try press(#selector(NSResponder.cancelOperation(_:)), field, coordinator)
        #expect(!coordinator.isDropdownOpen)
        #expect(field.currentEditor() != nil)
        #expect(field.stringValue == "zzz")
        // ↓ brings it back.
        try press(#selector(NSResponder.moveDown(_:)), field, coordinator)
        #expect(coordinator.isDropdownOpen)
        try press(#selector(NSResponder.cancelOperation(_:)), field, coordinator)
        try press(#selector(NSResponder.cancelOperation(_:)), field, coordinator)
        #expect(field.currentEditor() == nil)
        #expect(field.stringValue == "http://localhost/home")
        #expect(tab.addressBarText == "http://localhost/home")
        // Idle again: truncates instead of scrolling.
        #expect(field.cell?.isScrollable == false)
        #expect(field.lineBreakMode == .byTruncatingTail)

        // Return with no row selected loads the typed text.
        #expect(window.makeFirstResponder(field))
        try type("localhost:\(server.port)/next", into: field)
        #expect(coordinator.isDropdownOpen)
        try press(#selector(NSResponder.insertNewline(_:)), field, coordinator)
        #expect(!coordinator.isDropdownOpen)
        #expect(field.currentEditor() == nil)
        try await waitForTitle(tab, "Next")
        #expect(tab.currentURLString == "http://localhost:\(server.port)/next")
    }

    /// A Return key event as AppKit delivers it to the field editor.
    @MainActor
    private func returnKey(_ flags: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    }

    @Test @MainActor
    func shiftReturnAsksTheAssistantWithoutNavigatingWhateverTheCurrentEvent() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>Home</title>", base: "http://localhost/home")
        try await settle()
        let (window, _, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        var asked: [String] = []
        coordinator.askAgent = { askedTab, prompt in
            #expect(askedTab === tab)
            asked.append(prompt)
        }

        // Keys delivered straight to the field editor: NSApp.currentEvent is unrelated (or
        // nil), so only the editor's own key event can tell Shift was down.
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? PCodeBrowserAddressField.AddressFieldEditor)
        try type("what is this page", into: field)
        editor.keyDown(with: try returnKey([.shift], in: window))
        #expect(asked == ["what is this page"])
        #expect(field.currentEditor() == nil)
        #expect(field.stringValue == "http://localhost/home")
        #expect(tab.addressBarText == "http://localhost/home")

        // Nothing typed: Shift-Return still never navigates.
        #expect(window.makeFirstResponder(field))
        editor.keyDown(with: try returnKey([.shift], in: window))
        #expect(asked == ["what is this page"])

        // Option-Return neither navigates nor adds a line break; through the window this time.
        try type("zzz", into: field)
        window.sendEvent(try returnKey([.option], in: window))
        #expect(field.currentEditor() != nil)
        #expect(field.stringValue == "zzz")
        #expect(asked == ["what is this page"])

        try await settle()
        #expect(!tab.webView.isLoading)
        #expect(tab.currentURLString == "http://localhost/home")
    }

    @Test @MainActor
    func dropdownFollowsTheFieldWhenAnAncestorMoves() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        let (window, container, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        #expect(window.makeFirstResponder(field))
        try type("abc", into: field)
        let before = try #require(coordinator.dropdownFrame)

        // The inspector divider moves the toolbar without resizing the window.
        container.setFrameOrigin(NSPoint(x: container.frame.minX + 120, y: container.frame.minY - 40))
        try await settle()
        let after = try #require(coordinator.dropdownFrame)
        #expect(after.minX == before.minX + 120)
        #expect(after.minY == before.minY - 40)

        // Leaving the window closes it.
        container.removeFromSuperview()
        #expect(!coordinator.isDropdownOpen)
    }

    @Test @MainActor
    func escapeAndTabSwitchRevertPreserveFailedNavigationURL() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let other = store.newTab()
        store.selectTab(tab.id)

        let failedURL = try #require(URL(string: "http://127.0.0.1:1/failed-page"))
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: failedURL,
                NSLocalizedDescriptionKey: "Could not connect to the server.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error)
        try await settle()

        let (window, _, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        coordinator.show(tab)
        #expect(field.stringValue == failedURL.absoluteString)

        // Esc reverts back to the failed URL rather than blanking the bar.
        #expect(window.makeFirstResponder(field))
        try type("edited-text", into: field)
        try press(#selector(NSResponder.cancelOperation(_:)), field, coordinator)
        try press(#selector(NSResponder.cancelOperation(_:)), field, coordinator)
        #expect(field.currentEditor() == nil)
        #expect(field.stringValue == failedURL.absoluteString)
        #expect(tab.addressBarText == failedURL.absoluteString)

        // Abandoning an edit via tab switch also reverts to the failed URL.
        #expect(window.makeFirstResponder(field))
        try type("abandoned-text", into: field)
        coordinator.show(other)
        try await settle()
        #expect(tab.addressBarText == failedURL.absoluteString)
        coordinator.show(tab)
        #expect(field.stringValue == failedURL.absoluteString)
    }

    @Test @MainActor
    func newBlankTabFocusesAddressFieldOnceWithoutStealingOnRerendersOrRemounts() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }
        let first = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(first, "<title>One</title>", base: "http://localhost/one")
        try await settle()

        let (window, _, field, coordinator) = makeField(first)
        defer { coordinator.detach(); window.close() }
        var focusEvents: [Bool] = []
        coordinator.onFocusChange = { focusEvents.append($0) }
        coordinator.show(first)
        #expect(field.currentEditor() == nil)

        // Switching directly to a new blank tab while already editing keeps editing alive
        // (never firing onFocusChange(false) that would tear down BrowserOmnibox).
        #expect(window.makeFirstResponder(field))
        try type("unfinished", into: field)
        try await settle()
        focusEvents.removeAll()

        let blank = store.newTab()
        blank.requestAddressFocus()
        #expect(blank.hasPendingAddressFocus)
        coordinator.show(blank)
        try await waitUntil { field.currentEditor() != nil && !blank.hasPendingAddressFocus }
        #expect(coordinator.tab === blank)
        #expect(field.stringValue.isEmpty)
        #expect(field.currentEditor()?.string == "")
        #expect(!focusEvents.contains(false))
        #expect(first.addressBarText == first.displayedURLString)

        // Moving focus elsewhere and re-rendering the same tab must not steal focus back.
        #expect(window.makeFirstResponder(blank.webView))
        #expect(field.currentEditor() == nil)
        coordinator.show(blank)
        try await settle()
        #expect(field.currentEditor() == nil)

        // Switching away and back does not replay the already-consumed focus request.
        coordinator.show(first)
        try await settle()
        #expect(field.currentEditor() == nil)
        coordinator.show(blank)
        try await settle()
        #expect(field.currentEditor() == nil)

        // Mounting a brand-new Coordinator (e.g. pop-out, dock, split, sidebar toggle)
        // must NOT replay a focus request that was already consumed on the tab.
        let (window2, _, field2, coordinator2) = makeField(blank)
        defer { coordinator2.detach(); window2.close() }
        coordinator2.show(blank)
        try await settle()
        #expect(field2.currentEditor() == nil)

        // Opening a tab with no focus request leaves focus alone.
        let loaded = store.newTab()
        coordinator.show(loaded)
        try await settle()
        #expect(field.currentEditor() == nil)
    }

    @Test @MainActor
    func focusIfRequestedRetriesAfterWindowAttachmentAndSheetDismissal() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        // 1. Field not yet in a window: token stays pending until view moves into a window.
        let delayed = store.newTab()
        delayed.requestAddressFocus()
        let unattachedField = PCodeBrowserAddressField.AddressTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        let unattachedCoord = PCodeBrowserAddressField.Coordinator()
        defer { unattachedCoord.detach() }
        unattachedCoord.attach(unattachedField, tab: delayed)
        try await settle()
        #expect(unattachedField.currentEditor() == nil)
        #expect(delayed.hasPendingAddressFocus)

        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(unattachedField)
        try await waitUntil { unattachedField.currentEditor() != nil && !delayed.hasPendingAddressFocus }
        #expect(unattachedField.currentEditor() != nil)

        // 2. Window has an attached sheet (e.g. dismissing ⌘T palette): token stays pending
        // until the sheet finishes dismissing, then lands focus cleanly.
        let (sheetWindow, _, sheetField, sheetCoord) = makeField(store.activeTab)
        defer { sheetCoord.detach(); sheetWindow.close() }
        sheetWindow.orderBack(nil)
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheetWindow.beginSheet(sheet) { _ in }
        try await waitUntil { sheetWindow.attachedSheet != nil }

        let sheetBlank = store.newTab()
        sheetBlank.requestAddressFocus()
        sheetCoord.show(sheetBlank)
        try await settle()
        #expect(sheetField.currentEditor() == nil)
        #expect(sheetBlank.hasPendingAddressFocus)

        sheetWindow.endSheet(sheet)
        try await waitUntil { sheetWindow.attachedSheet == nil && sheetField.currentEditor() != nil && !sheetBlank.hasPendingAddressFocus }
        #expect(sheetField.currentEditor() != nil)
        #expect(!sheetBlank.hasPendingAddressFocus)

        // 3. Loading a URL or opening deferred clears any unconsumed focus request.
        let navigated = store.newTab()
        navigated.requestAddressFocus()
        #expect(navigated.hasPendingAddressFocus)
        navigated.openDeferred(try #require(URL(string: "https://example.com/deferred")))
        #expect(!navigated.hasPendingAddressFocus)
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
        // The host is its own element, ahead of whatever the page calls itself.
        #expect(search.rows[0].host == "site0.com")
        #expect(search.rows[0].pageTitle == "Site 0")
        #expect(last.host == nil)
        #expect(PCodeBrowserAddressSuggestions.Row.history(Self.entry("https://www.x.org/a")).pageTitle == nil)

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
