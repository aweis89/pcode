import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ghostty

struct PCodeBrowserPaletteTests {
    typealias Palette = PCodeBrowserPalette

    private let engine = PCodeBrowserSearchEngine()
    private let docs = Palette.Tab(id: UUID(), title: "Swift Docs", url: "https://www.swift.org/documentation/")
    private let pinned = Palette.Tab(id: UUID(), title: "Mail", url: "https://mail.example.com/", pinned: true)
    private let fuzzy = Palette.Tab(id: UUID(), title: "Run unit stuff", url: "https://ci.example.com/")

    private func history(_ url: String, _ title: String = "") -> PCodeBrowserHistoryEntry {
        PCodeBrowserHistoryEntry(url: url, title: title, lastVisit: Date(timeIntervalSince1970: 0), visitCount: 1)
    }

    @Test @MainActor func projectBookmarksSwitchWithContextAndStayInProfile() throws {
        let registry = PCodeBrowserRegistry(file: nil)
        let profile = UUID()
        let shared = try #require(registry.saveBookmark(url: URL(string: docs.url)!, title: "Docs", profileID: profile,
                                                        projectPath: nil))
        let local = try #require(registry.saveBookmark(url: URL(string: pinned.url)!, title: "Inbox", profileID: profile,
                                                       projectPath: "/one", folder: "Alerts", tags: ["watch"]))
        let rows = PCodeBrowserPaletteView.bookmarkRows(registry: registry, profileID: profile, project: "/one")
        #expect(rows.map(\.id) == [local.id, shared.id])
        #expect(PCodeBrowserPaletteView.bookmarkRows(registry: registry, profileID: profile, project: "/two").map(\.id) == [shared.id])
        #expect(PCodeBrowserPaletteView.bookmarkRows(registry: registry, profileID: UUID(), project: "/one").isEmpty)
        let empty = Palette(query: "", mode: .all, tabs: [], saved: rows, history: [], engine: engine)
        #expect(empty.items == [.newBlankTab, .saved(rows[0]), .saved(rows[1])])
        let query = Palette(query: "alerts watch", mode: .all, tabs: [], saved: rows, history: [], engine: engine)
        #expect(query.action([]) == .restore(.project, local.id))
        #expect(registry.suggestionBoosts(profileID: profile, project: "/two")[local.url] == nil)
    }

    @Test func savedResultsRestoreByIdentityAndReplaceDuplicateHistory() {
        for source in [Palette.Saved.Source.pin, .recent, .archive] {
            let row = Palette.Saved(source: source, id: UUID(), title: "Handbook", url: docs.url,
                                    details: ["Reading", "Work"])
            let entry = history(row.url, row.title)
            let palette = Palette(query: "work reading hand", mode: .all, tabs: [], saved: [row],
                                  history: [entry], engine: engine)
            #expect(palette.selectedItem == .saved(row))
            #expect(!palette.items.contains(.history(entry)))
            #expect(palette.action([]) == .restore(source, row.id))
            #expect(palette.commandReturnHintLabel == nil)
            let pasted = Palette(query: row.url, mode: .all, tabs: [], saved: [row], history: [], engine: engine)
            #expect(pasted.items.contains(.saved(row)))
            #expect(pasted.selectedItem == .open(URL(string: row.url)!))
            let tabs = Palette(query: "hand", mode: .tabs, tabs: [], saved: [row], history: [], engine: engine)
            #expect(tabs.items == [.newBlankTab])
        }
    }

    @Test
    func emptyQueryLeadsWithNewBlankTabThenPinnedThenTabs() {
        let palette = Palette(query: "", mode: .all, tabs: [docs, pinned], history: [], engine: engine)
        #expect(palette.items == [.newBlankTab, .tab(pinned), .tab(docs)])
        #expect(palette.action([]) == .newBlankTab)
    }

    @Test
    func tabModeListsOnlyTabsFirst() {
        let palette = Palette(query: "", mode: .tabs, tabs: [docs, pinned], history: [history("https://a.com/")],
                              engine: engine)
        #expect(palette.items == [.tab(pinned), .tab(docs), .newBlankTab])
        #expect(palette.action([]) == .switchTo(pinned.id, beside: false))
        let searched = Palette(query: "swift", mode: .tabs, tabs: [docs, pinned], history: [], engine: engine)
        #expect(searched.items == [.tab(docs), .newBlankTab])
        // As the old switcher: Cmd-Return is a fresh tab, Shift-Return does nothing.
        #expect(searched.action(.command) == .newBlankTab)
        #expect(searched.action(.shift) == nil)
    }

    @Test
    func tabModeListsEveryMatchWhileAllCapsTabs() {
        let many = (0..<12).map { Palette.Tab(id: UUID(), title: "Page \($0)", url: "https://p\($0).example.com/") }
        let tabs = Palette(query: "page", mode: .tabs, tabs: many, history: [], engine: engine)
        #expect(tabs.items.count == 13)
        let all = Palette(query: "page", mode: .all, tabs: many, history: [], engine: engine)
        #expect(all.items.filter { if case .tab = $0 { return true } else { return false } }.count == Palette.tabLimit)
    }

    @Test
    func textMatchingATabSwitchesFirstThenOffersSearchAskAndBlankTab() throws {
        let palette = Palette(query: "swift", mode: .all, tabs: [docs, pinned],
                              history: [history("https://forums.swift.org/", "Forums")], engine: engine)
        let search = try #require(engine.searchURL(for: "swift"))
        #expect(palette.items == [
            .tab(docs), .history(history("https://forums.swift.org/", "Forums")),
            .search(query: "swift", engineName: engine.displayName, url: search),
            .ask(prompt: "swift"), .newBlankTab,
        ])
        #expect(palette.action([]) == .switchTo(docs.id, beside: false))
        #expect(palette.action(.option) == .switchTo(docs.id, beside: true))
        #expect(palette.action(.command) == .load(URL(string: docs.url)!, newTab: true))
    }

    @Test
    func fuzzyOnlyMatchesRankAfterTheWebSearch() throws {
        #expect(PCodePickMatch.fuzzy("rust", "run unit stuff"))
        let palette = Palette(query: "rust", mode: .all, tabs: [fuzzy], history: [], engine: engine)
        let search = try #require(engine.searchURL(for: "rust"))
        #expect(palette.items.first == .search(query: "rust", engineName: engine.displayName, url: search))
        #expect(palette.items.contains(.tab(fuzzy)))
        #expect(palette.action([]) == .load(search, newTab: true))
        #expect(palette.action(.command) == .load(search, newTab: false))
    }

    @Test
    func typedURLOpensFirstEvenWhenATabMentionsIt() throws {
        let palette = Palette(query: "swift.org", mode: .all, tabs: [docs], history: [], engine: engine)
        let url = try #require(PCodeBrowserAddressBar.url(for: "swift.org"))
        #expect(palette.items.first == .open(url))
        #expect(palette.items.dropFirst().first == .tab(docs))
        #expect(palette.action([]) == .load(url, newTab: true))
        #expect(palette.action(.command) == .load(url, newTab: false))
        #expect(palette.returnHintLabel == "New Tab")
        #expect(palette.commandReturnHintLabel == "Current Tab")
    }

    @Test
    func historyAlreadyOpenInATabIsLeftToTheTab() {
        let open = history("https://www.swift.org/documentation/", "Swift Docs")
        let palette = Palette(query: "swift", mode: .all, tabs: [docs], history: [open], engine: engine)
        #expect(!palette.items.contains(.history(open)))
    }

    @Test
    func shiftReturnAsksTheAgentWithTheTypedTextWhateverIsSelected() {
        var palette = Palette(query: "  summarize this  ", mode: .all, tabs: [docs], history: [], engine: engine)
        #expect(palette.action(.shift) == .ask(prompt: "summarize this"))
        palette.move(-1)
        #expect(palette.selectedItem == .newBlankTab)
        #expect(palette.action(.shift) == .ask(prompt: "summarize this"))
        palette.move(-1)
        #expect(palette.action([]) == .ask(prompt: "summarize this"))
    }

    @Test
    func arrowsWrap() {
        var palette = Palette(query: "", mode: .all, tabs: [docs], history: [], engine: engine)
        #expect(palette.selection == 0)
        palette.move(1)
        #expect(palette.selectedItem == .tab(docs))
        palette.move(1)
        #expect(palette.selectedItem == .newBlankTab)
        palette.move(-1)
        #expect(palette.selectedItem == .tab(docs))
    }

    @Test
    func tabDetailsMatchAndUrlPrefixRanksFirst() {
        let project = Palette.Tab(id: UUID(), title: "Dashboard", url: "https://grafana.example.com/",
                                  details: ["Work profile", "/src/api"])
        #expect(Palette.score(terms: ["work"], tab: project) == 1)
        #expect(Palette.score(terms: ["grafana"], tab: project) == 0)
        #expect(Palette.score(terms: ["nothing"], tab: project) == nil)
        let palette = Palette(query: "api", mode: .tabs, tabs: [docs, project], history: [], engine: engine)
        #expect(palette.items == [.tab(project), .newBlankTab])
    }

    @Test
    @MainActor
    func closingTheLastBrowserTabLeavesTheEmptyBrowser() {
        let store = PCodeInspectorBrowserStore(supportsAgent: false, settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { store.teardown() }
        let second = store.newTab()
        #expect(!PCodeWorkspace.isEmptyBrowser(store))
        for tab in store.tabs where tab.id != second.id { store.closeTab(tab.id) }
        second.addressBarText = "typed"
        #expect(!PCodeWorkspace.isEmptyBrowser(store))
        store.closeTab(second.id)
        #expect(store.tabs.count == 1)
        #expect(PCodeWorkspace.isEmptyBrowser(store))
    }

    @Test
    func favoritesAppearInAllModeDeduplicateHistoryAndOpenByID() {
        let wiki = Palette.Favorite(id: UUID(), title: "Engineering Wiki", url: "https://wiki.example.com/")
        let empty = Palette(query: "", mode: .all, tabs: [docs], favorites: [wiki], history: [], engine: engine)
        #expect(empty.items == [.newBlankTab, .favorite(wiki), .tab(docs)])

        let tabsOnly = Palette(query: "", mode: .tabs, tabs: [docs], favorites: [wiki], history: [], engine: engine)
        #expect(tabsOnly.items == [.tab(docs), .newBlankTab])

        let dupHistory = history("https://wiki.example.com/", "Engineering Wiki")
        let searched = Palette(query: "wiki", mode: .all, tabs: [docs], favorites: [wiki], history: [dupHistory], engine: engine)
        #expect(searched.items.first == .favorite(wiki))
        #expect(!searched.items.contains(.history(dupHistory)))
        #expect(searched.action([]) == .openFavorite(wiki.id, newTab: false))
        #expect(searched.action(.command) == .openFavorite(wiki.id, newTab: true))
    }

    @Test
    @MainActor
    func modifierReturnShortcutsUseCurrentQueryAndSelection() throws {
        var actions: [Palette.Action] = []
        let view = PCodeBrowserPaletteContent(
            mode: .all,
            showsModePicker: true,
            showsBesideSessionHint: true,
            width: 580,
            buildPalette: { [docs, engine] query, mode in
                Palette(query: query, mode: mode, tabs: [docs], history: [], engine: engine)
            },
            onAction: { actions.append($0) },
            dismiss: {}
        )
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findSearchField(in root: NSView) -> NSSearchField? {
            if let field = root as? NSSearchField { return field }
            for subview in root.subviews {
                if let field = findSearchField(in: subview) { return field }
            }
            return nil
        }

        func returnEvent(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36
            ))
        }

        let field = try #require(findSearchField(in: host))
        window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        let exampleURL = try #require(URL(string: "https://example.com"))

        // 1. Typing a URL then pressing ↩ opens it in a new tab; ⌘↩ loads it in the current tab.
        editor.insertText("example.com", replacementRange: editor.selectedRange())
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        _ = field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(window.performKeyEquivalent(with: try returnEvent(.command)))

        // 2. Typing a question then pressing ⇧↩ must ask the agent with that prompt.
        editor.string = ""
        editor.insertText("summarize this", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(window.performKeyEquivalent(with: try returnEvent(.shift)))

        // 3. Clearing the query, moving selection down to the open tab, then ⌥↩ opens it beside the session.
        editor.string = ""
        editor.didChangeText()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        _ = field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(window.performKeyEquivalent(with: try returnEvent(.option)))

        // 4. Typing while selection != 0 resets selection synchronously before an immediate ⌘↩.
        editor.insertText("example.com", replacementRange: editor.selectedRange())
        #expect(window.performKeyEquivalent(with: try returnEvent(.command)))

        #expect(actions == [
            .load(exampleURL, newTab: true),
            .load(exampleURL, newTab: false),
            .ask(prompt: "summarize this"),
            .switchTo(docs.id, beside: true),
            .load(exampleURL, newTab: false),
        ])
    }

    @Test
    func footerHintsMatchSelectedItemAndMode() throws {
        let wiki = Palette.Favorite(id: UUID(), title: "Wiki", url: "https://wiki.example.com/")
        var palette = Palette(query: "", mode: .all, tabs: [docs], favorites: [wiki], history: [], engine: engine)
        #expect(palette.returnHintLabel == "New Tab")
        #expect(palette.commandReturnHintLabel == nil)

        palette.move(1) // favourite
        #expect(palette.returnHintLabel == "Open")
        #expect(palette.commandReturnHintLabel == "New Tab")

        palette.move(1) // open tab
        #expect(palette.returnHintLabel == "Switch")
        #expect(palette.commandReturnHintLabel == "New Tab")

        let hist = history("https://forums.swift.org/", "Forums")
        var searched = Palette(query: "forums", mode: .all, tabs: [], history: [hist], engine: engine)
        #expect(searched.selectedItem == .history(hist))
        #expect(searched.action([]) == .load(try #require(URL(string: hist.url)), newTab: true))
        #expect(searched.action(.command) == .load(try #require(URL(string: hist.url)), newTab: false))
        #expect(searched.returnHintLabel == "New Tab")
        #expect(searched.commandReturnHintLabel == "Current Tab")

        searched.move(-2) // .ask
        #expect(searched.returnHintLabel == "Ask Agent")
        #expect(searched.commandReturnHintLabel == nil)

        let tabsMode = Palette(query: "", mode: .tabs, tabs: [docs], history: [], engine: engine)
        #expect(tabsMode.returnHintLabel == "Switch")
        #expect(tabsMode.commandReturnHintLabel == "New Tab")

        let tabsModeBlank = Palette(query: "no-match", mode: .tabs, tabs: [docs], history: [], engine: engine)
        #expect(tabsModeBlank.selectedItem == .newBlankTab)
        #expect(tabsModeBlank.returnHintLabel == "New Tab")
        #expect(tabsModeBlank.commandReturnHintLabel == nil)

        let blankTab = Palette.Tab(id: UUID(), title: "", url: "")
        var blankTabPalette = Palette(query: "", mode: .all, tabs: [blankTab], history: [], engine: engine)
        blankTabPalette.move(1)
        #expect(blankTabPalette.selectedItem == .tab(blankTab))
        #expect(blankTabPalette.returnHintLabel == "Switch")
        #expect(blankTabPalette.commandReturnHintLabel == nil)

        let searchPalette = Palette(query: "rust", mode: .all, tabs: [], history: [], engine: engine)
        #expect(searchPalette.returnHintLabel == "New Tab")
        #expect(searchPalette.commandReturnHintLabel == "Current Tab")
    }

    @Test
    @MainActor
    func canReuseBlankTabRespectsContentSpaceAndProfile() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let workProfile = try #require(settings.addProfile(name: "Work"))
        let store = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        let registry = PCodeBrowserRegistry(file: nil)
        defer { registry.stop(); store.teardown() }
        registry.sync(global: store, sessions: [])

        // Initial pristine blank placeholder is reusable in the global browser, unless a different project is forced
        // or the browser assistant has scoped it.
        let blank = store.activeTab
        #expect(Palette.canReuseBlankTab(blank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))
        #expect(!Palette.canReuseBlankTab(blank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: true))
        #expect(!Palette.canReuseBlankTab(
            blank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false,
            isAssistantScoped: true))

        // Typing into the address bar makes it non-blank.
        blank.addressBarText = "https://example.com"
        #expect(!Palette.canReuseBlankTab(blank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))

        // Pinned or renamed blank tabs are not reused.
        let pinnedBlank = store.newTab()
        registry.refresh()
        #expect(Palette.canReuseBlankTab(pinnedBlank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))
        registry.setPinned([pinnedBlank.id], true)
        #expect(!Palette.canReuseBlankTab(pinnedBlank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))

        let renamedBlank = store.newTab()
        registry.refresh()
        registry.rename(renamedBlank.id, to: "Scratch")
        #expect(!Palette.canReuseBlankTab(renamedBlank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))

        // Space mismatch (same profile) blocks reuse.
        let personalBlank = store.newTab()
        registry.refresh()
        _ = registry.addSpace(name: "Other")
        #expect(!Palette.canReuseBlankTab(personalBlank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))

        // Profile mismatch in the active space blocks reuse; matching profile and space allows reuse.
        _ = registry.addSpace(name: "Work", profileID: workProfile.id)
        let defaultProfileBlank = store.newTab()
        #expect(!Palette.canReuseBlankTab(defaultProfileBlank, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))

        let workTab = store.newTab(profileID: workProfile.id)
        #expect(Palette.canReuseBlankTab(workTab, in: store, registry: registry, isGlobalBrowser: true, hasExplicitProject: false))

        // Session store blank tabs shared with the agent are never reused.
        let sessionStore = PCodeInspectorBrowserStore(requiresTabConsent: true, settings: settings)
        defer { sessionStore.teardown() }
        let sharedBlank = sessionStore.newTab()
        #expect(Palette.canReuseBlankTab(sharedBlank, in: sessionStore, registry: registry, isGlobalBrowser: false, hasExplicitProject: false))
        sessionStore.setAgentAllowed(true, for: sharedBlank)
        #expect(!Palette.canReuseBlankTab(sharedBlank, in: sessionStore, registry: registry, isGlobalBrowser: false, hasExplicitProject: false))
    }
}
