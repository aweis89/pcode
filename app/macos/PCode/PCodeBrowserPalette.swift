import AppKit
import SwiftUI

@MainActor
extension PCodeWorkspace {
    var browserBookmarkProject: String? {
        displayedBrowserStore.projectPath ?? browserCurrentProjectPath
    }

    func openLibraryBookmark(_ id: UUID) {
        guard let item = browserRegistry.libraryBookmarks.first(where: { $0.id == id }),
              globalBrowserStore.settings.profile(id: item.profileID) != nil,
              let url = URL(string: item.url),
              let tab = browserRegistry.openExternalLink(url, profileID: item.profileID) else { return }
        showBrowserTab(tab.id)
    }
}

extension PCodeBrowserRegistry {
    func suggestionBoosts(profileID: UUID, project: String?) -> [String: Double] {
        var boosts: [String: Double] = [:]
        for item in libraryBookmarks where item.profileID == profileID {
            if item.projectPath == nil { boosts[item.url] = max(1, boosts[item.url, default: 0]) }
            else if item.projectPath == project { boosts[item.url] = 3 }
        }
        for favorite in favorites where favorite.profileID == profileID {
            boosts[favorite.url, default: 0] += 2
        }
        return boosts
    }
}

// MARK: - Model

/// The Browser's ⌘T command centre: one field that switches to an open tab, opens history,
/// a typed URL or a web search, or hands the text to the browser agent. ⌃⌘G opens it in tab
/// mode. Pure, so ranking, selection and what each key does are testable without a window.
struct PCodeBrowserPalette: Equatable {
    enum Mode: Hashable { case all, tabs }

    /// An open tab as the palette searches it.
    struct Tab: Equatable {
        let id: UUID
        let title: String
        let url: String
        /// Profile, project, session and folder names, which also match.
        var details: [String] = []
        var pinned = false
    }

    /// A saved favourite as the palette searches it.
    struct Favorite: Equatable {
        let id: UUID
        let title: String
        let url: String
        var details: [String] = []
    }

    /// A Browser action listed when the typed text names it ("mute", "history", "import").
    enum Command: Equatable {
        /// Mutes or unmutes the current tab; `muted` is its state now.
        case toggleMute(muted: Bool)
        case showHistory
        case library
        case bookmark(project: Bool)
        case importBookmarks(PCodeBrowserBookmarkLocation)
        case importBookmarksFile
        case exportBookmarks

        var title: String {
            switch self {
            case .toggleMute(let muted): return PCodeBrowserAudio.toggleTitle(muted: muted)
            case .showHistory: return "Show History"
            case .library: return "Open Browser Library"
            case .bookmark(let project): return project ? "Bookmark for This Project" : "Bookmark for All Projects"
            case .importBookmarks(let location): return "Import Bookmarks from \(location.displayName)"
            case .importBookmarksFile: return "Import Bookmarks from HTML File…"
            case .exportBookmarks: return "Export Bookmarks…"
            }
        }

        var icon: String {
            switch self {
            case .toggleMute(let muted): return muted ? "speaker.wave.2" : "speaker.slash"
            case .showHistory: return "clock"
            case .library: return "books.vertical"
            case .bookmark: return "bookmark"
            case .importBookmarks, .importBookmarksFile: return "square.and.arrow.down"
            case .exportBookmarks: return "square.and.arrow.up"
            }
        }

        /// Extra words the command matches besides its title.
        var keywords: [String] {
            switch self {
            case .toggleMute: return ["audio", "sound", "silence", "volume"]
            case .showHistory: return ["visited", "timeline", "recent"]
            case .library: return ["manage", "bookmarks", "tags", "folders", "archive", "agent history"]
            case .bookmark: return ["save", "page", "add"]
            case .importBookmarks, .importBookmarksFile: return ["favourites", "favorites", "pinned"]
            case .exportBookmarks: return ["favourites", "favorites", "pinned", "html", "save"]
            }
        }
    }

    /// These rows restore registry records, never a bare URL in the current tab.
    struct Saved: Equatable {
        enum Source: String {
            case project = "Project Bookmarks"
            case shared = "Shared Bookmarks"
            case pin = "Closed Pins"
            case recent = "Recently Closed"
            case archive = "Archive"

            var action: String { self == .project || self == .shared ? "Open" : "Reopen" }

            var icon: String {
                switch self {
                case .project: return "folder"
                case .shared: return "bookmark.fill"
                case .pin: return "pin"
                case .recent: return "arrow.uturn.backward"
                case .archive: return "archivebox"
                }
            }
        }
        let source: Source
        let id: UUID
        let title: String
        let url: String
        let details: [String]
    }

    enum Item: Equatable {
        case saved(Saved)
        case tab(Tab)
        case favorite(Favorite)
        case history(PCodeBrowserHistoryEntry)
        case command(Command)
        /// The typed text names a URL.
        case open(URL)
        /// Search the configured engine for the typed text.
        case search(query: String, engineName: String, url: URL)
        case ask(prompt: String)
        case newBlankTab

        /// What a load or Cmd-Return opens.
        var url: URL? {
            switch self {
            case .tab(let tab): return URL(string: tab.url).flatMap { $0.scheme == nil ? nil : $0 }
            case .saved(let row): return URL(string: row.url)
            case .favorite(let fav): return URL(string: fav.url).flatMap { $0.scheme == nil ? nil : $0 }
            case .history(let entry): return URL(string: entry.url)
            case .open(let url), .search(_, _, let url): return url
            case .ask, .newBlankTab, .command: return nil
            }
        }

        var section: String? {
            switch self {
            case .tab(let tab): return tab.pinned ? "Pinned" : "Open Tabs"
            case .saved(let row): return row.source.rawValue
            case .favorite: return "Favourites"
            case .history: return "History"
            case .command: return "Commands"
            case .open, .search, .ask, .newBlankTab: return nil
            }
        }
    }

    /// What Return (with `Modifiers`) does with the selected item.
    enum Action: Equatable {
        /// Show an open tab; `beside` puts it next to the session (Option-Return).
        case switchTo(UUID, beside: Bool)
        /// Open or switch to a saved favourite in its profile (`newTab` opens a fresh copy in that profile).
        case openFavorite(UUID, newTab: Bool)
        case restore(Saved.Source, UUID)
        /// Load in the current tab, or a new one.
        case load(URL, newTab: Bool)
        /// Open the browser agent on the current tab with this prompt prefilled.
        case ask(prompt: String)
        case newBlankTab
        case command(Command)
    }

    struct Modifiers: OptionSet {
        let rawValue: Int
        static let command = Modifiers(rawValue: 1)
        static let shift = Modifiers(rawValue: 2)
        static let option = Modifiers(rawValue: 4)

        init(rawValue: Int) { self.rawValue = rawValue }

        init(_ flags: NSEvent.ModifierFlags) {
            var value: Modifiers = []
            if flags.contains(.command) { value.insert(.command) }
            if flags.contains(.shift) { value.insert(.shift) }
            if flags.contains(.option) { value.insert(.option) }
            self = value
        }
    }

    /// Matching tabs listed while typing; empty, every tab is listed.
    static let tabLimit = 8

    let query: String
    let mode: Mode
    let items: [Item]
    private(set) var selection: Int?

    /// `tabs` in their display priority (the registry's recency, session first beside a
    /// pane); `history` already filtered for `query` (`PCodeBrowserHistory.suggestions`).
    init(query: String, mode: Mode, tabs: [Tab], favorites: [Favorite] = [], saved: [Saved] = [],
         history: [PCodeBrowserHistoryEntry], engine: PCodeBrowserSearchEngine, commands: [Command] = []) {
        self.query = query
        self.mode = mode
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = PCodePickMatch.terms(trimmed)
        let pinnedFirst = tabs.filter(\.pinned) + tabs.filter { !$0.pinned }

        guard !terms.isEmpty else {
            let listed = pinnedFirst.map(Item.tab)
            // The old ⌘T is one Return away; ⌃⌘G leads with the tabs.
            let bookmarks = saved.filter { $0.source == .project || $0.source == .shared }
            let suggested = bookmarks.prefix(Self.tabLimit).map(Item.saved)
            items = mode == .tabs ? listed + [.newBlankTab] : [.newBlankTab] + suggested + favorites.map(Item.favorite) + listed
            selection = items.isEmpty ? nil : 0
            return
        }

        // Fuzzy word prefixes are loose ("rust" finds "Run unit stuff"), so a tab or page
        // matched only that way ranks after the typed URL or search.
        let scored = pinnedFirst.compactMap { tab in Self.score(terms: terms, tab: tab).map { (tab, $0) } }
            .enumerated()
            .sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }
            .map(\.element)
            .prefix(mode == .all ? Self.tabLimit : .max)
        let strong = { (tab: Tab) in
            Self.isStrong(terms: terms, texts: [PCodeBrowserHistory.displayURL(tab.url), tab.title] + tab.details)
        }
        let strongTabs = scored.filter { strong($0.0) }.map { Item.tab($0.0) }
        let weakTabs = scored.filter { !strong($0.0) }.map { Item.tab($0.0) }
        guard mode == .all else {
            items = strongTabs + weakTabs + [.newBlankTab]
            selection = 0
            return
        }

        let scoredFavorites = favorites.compactMap { fav in
            Self.score(terms: terms, url: fav.url, title: fav.title, details: fav.details).map { (fav, $0) }
        }
            .enumerated()
            .sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }
            .map(\.element)
            .prefix(Self.tabLimit)
        let strongFav = { (fav: Favorite) in
            Self.isStrong(terms: terms, texts: [PCodeBrowserHistory.displayURL(fav.url), fav.title] + fav.details)
        }
        let strongFavorites = scoredFavorites.filter { strongFav($0.0) }.map { Item.favorite($0.0) }
        let weakFavorites = scoredFavorites.filter { !strongFav($0.0) }.map { Item.favorite($0.0) }

        // Keep the registry's order within each section. A large import shouldn't
        // crowd the archive or recent tabs out of the results.
        var counts: [Saved.Source: Int] = [:]
        let matches = saved.filter { row in
            guard counts[row.source, default: 0] < Self.tabLimit,
                  Self.isStrong(terms: terms, texts: [row.url, PCodeBrowserHistory.displayURL(row.url), row.title] + row.details)
            else { return false }
            counts[row.source, default: 0] += 1
            return true
        }
        let savedItems = matches.map(Item.saved)

        // The address bar's own rows: history matches, then one open-or-search row.
        let open = Set(
            (tabs.map(\.url) + favorites.map(\.url) + matches.map(\.url))
                .compactMap { URL(string: $0).flatMap(PCodeBrowserHistory.key(for:)) }
        )
        let address = PCodeBrowserAddressSuggestions(
            query: trimmed, history: history.filter { !open.contains($0.url) }, engine: engine)
        var strongHistory: [Item] = []
        var weakHistory: [Item] = []
        var web: [Item] = []
        for row in address.rows {
            switch row {
            case .history(let entry):
                if Self.isStrong(terms: terms, texts: [PCodeBrowserHistory.displayURL(entry.url), entry.title]) {
                    strongHistory.append(.history(entry))
                } else {
                    weakHistory.append(.history(entry))
                }
            case .open(let url): web.append(.open(url))
            case .search(let query, let engineName, let url): web.append(.search(query: query, engineName: engineName, url: url))
            }
        }
        // Commands match their title or keywords as substrings only, so stray letters never list them.
        let matchedCommands = commands.filter {
            Self.isStrong(terms: terms, texts: [$0.title] + $0.keywords)
        }.map(Item.command)
        // A typed URL is what the user meant, even if a tab mentions it.
        let isURL = web.contains { if case .open = $0 { return true } else { return false } }
        let local = strongTabs + strongFavorites + savedItems + strongHistory + matchedCommands
        let leading = isURL ? web + local : local + web
        items = leading + weakTabs + weakFavorites + weakHistory + [.ask(prompt: trimmed), .newBlankTab]
        selection = 0
    }

    var selectedItem: Item? { selection.map { items[$0] } }

    /// ↑/↓, wrapping around.
    mutating func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        let current = selection ?? (delta > 0 ? -1 : 0)
        selection = ((current + delta) % items.count + items.count) % items.count
    }

    mutating func select(_ index: Int) {
        if items.indices.contains(index) { selection = index }
    }

    /// Return switches to an open tab or favourite, and opens history, a typed URL, or a web
    /// search in a new tab. Cmd-Return flips that: a page loads in the current tab, while an
    /// open tab or favourite opens a fresh copy in a new tab. Shift-Return asks the agent about
    /// the current tab with the typed text; Option-Return shows a tab beside the session.
    func action(_ modifiers: Modifiers) -> Action? {
        let prompt = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Tab mode is the old ⌃⌘G switcher: Cmd-Return is a fresh tab, and nothing asks.
        if mode == .tabs {
            if modifiers.contains(.shift) { return nil }
            if modifiers.contains(.command) { return .newBlankTab }
        }
        if modifiers.contains(.shift) { return .ask(prompt: prompt) }
        guard let item = selectedItem else { return nil }
        switch item {
        case .tab(let tab):
            if modifiers.contains(.command), let url = item.url { return .load(url, newTab: true) }
            return .switchTo(tab.id, beside: modifiers.contains(.option))
        case .saved(let row): return .restore(row.source, row.id)
        case .favorite(let fav):
            return .openFavorite(fav.id, newTab: modifiers.contains(.command))
        case .history, .open, .search:
            guard let url = item.url else { return nil }
            return .load(url, newTab: !modifiers.contains(.command))
        case .ask(let prompt):
            return .ask(prompt: prompt)
        case .newBlankTab:
            return .newBlankTab
        case .command(let command):
            return .command(command)
        }
    }

    /// Label for the `↩` footer hint based on the selected item.
    var returnHintLabel: String {
        switch selectedItem {
        case .saved(let row): return row.source.action
        case .tab: return "Switch"
        case .favorite: return "Open"
        case .history, .open, .search, .newBlankTab: return "New Tab"
        case .ask: return "Ask Agent"
        case .command: return "Run"
        case nil: return "Open"
        }
    }

    /// Label for the `⌘↩` footer hint, or nil when `⌘↩` has no distinct action.
    var commandReturnHintLabel: String? {
        if mode == .tabs { return selectedItem == .newBlankTab ? nil : "New Tab" }
        switch selectedItem {
        case .history, .open, .search: return "Current Tab"
        case .tab: return selectedItem?.url == nil ? nil : "New Tab"
        case .favorite: return "New Tab"
        case .saved, .ask, .newBlankTab, .command, nil: return nil
        }
    }

    /// Whether a new-tab load from the palette should reuse `tab` instead of leaving an
    /// untouched blank tab behind.
    @MainActor
    static func canReuseBlankTab(
        _ tab: PCodeBrowserTab,
        in store: PCodeInspectorBrowserStore,
        registry: PCodeBrowserRegistry,
        isGlobalBrowser: Bool,
        hasExplicitProject: Bool,
        isAssistantScoped: Bool = false
    ) -> Bool {
        guard tab.isPristineBlank, !tab.agentActionLockHeld, !store.hasActiveAgentScope(for: tab.id),
              !store.isAgentAllowed(tab), !isAssistantScoped
        else {
            return false
        }
        guard isGlobalBrowser else { return true }
        guard !hasExplicitProject else { return false }
        let space = registry.spaceID(for: store) ?? registry.activeSpaceID
        if let spaceProfile = registry.profileID(in: space), tab.historyProfileID != spaceProfile {
            return false
        }
        registry.refresh()
        if let entry = registry.entries.first(where: { $0.id == tab.id }) {
            return entry.favoriteID == nil && !entry.pinned && entry.customTitle == nil
                && entry.belongs(to: space)
        }
        return tab.isPlaceholder
    }

    /// Lower is better, nil if a term matches nothing: per term 0 for a URL prefix (scheme
    /// and `www.` aside), 1 for a substring of any field, 2 for word prefixes only
    /// (`PCodePickMatch.fuzzy`), as history ranks its suggestions.
    static func score(terms: [String], tab: Tab) -> Int? {
        score(terms: terms, url: tab.url, title: tab.title, details: tab.details)
    }

    static func score(terms: [String], url rawURL: String, title: String, details: [String]) -> Int? {
        let url = PCodePickMatch.casefold(PCodeBrowserHistory.displayURL(rawURL))
        let texts = ([url, title] + details).map(PCodePickMatch.casefold)
        var total = 0
        for term in terms {
            if url.hasPrefix(term) {
                continue
            } else if texts.contains(where: { $0.contains(term) }) {
                total += 1
            } else if texts.contains(where: { PCodePickMatch.fuzzy(term, $0) }) {
                total += 2
            } else {
                return nil
            }
        }
        return total
    }

    /// Every term is a substring of some text, not just its word prefixes.
    static func isStrong(terms: [String], texts: [String]) -> Bool {
        let folded = texts.map(PCodePickMatch.casefold)
        return terms.allSatisfy { term in folded.contains { $0.contains(term) } }
    }
}

extension PCodeBrowserPalette.Tab {
    @MainActor init(_ entry: PCodeBrowserEntry) {
        self.init(
            id: entry.id,
            title: entry.title.isEmpty ? entry.tab.displayTitle : entry.title,
            url: entry.url,
            details: [entry.profileName, entry.projectPath, entry.sessionName, entry.folder].compactMap { $0 },
            pinned: entry.pinned)
    }
}

/// Which window shows the palette: the main window, or the popped-out Browser.
struct PCodeBrowserPaletteRequest: Identifiable, Equatable {
    let id = UUID()
    let mode: PCodeBrowserPalette.Mode
    let poppedOut: Bool
}

// MARK: - View

@MainActor
struct PCodeBrowserPaletteView: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    /// The session pane it was opened beside (the inspector's tab list), else the Browser.
    let pane: PCodeSessionPane?
    var mode: PCodeBrowserPalette.Mode = .all
    /// Where a new tab goes outside the full-width Browser (`newBrowserTab(forProject:)`).
    var newTabProject: String? = nil
    let dismiss: () -> Void
    @State private var detectedBookmarkLocations: [PCodeBrowserBookmarkLocation] = []

    private var store: PCodeInspectorBrowserStore { pane?.browserStore ?? workspace.displayedBrowserStore }

    private func buildPalette(query: String, mode current: PCodeBrowserPalette.Mode) -> PCodeBrowserPalette {
        var entries = registry.entries.filter { $0.belongs(to: workspace.activeSpace) }
        let project = pane?.projectPath ?? newTabProject ?? workspace.browserBookmarkProject
        if pane != nil || project != nil {
            let order = PCodeBrowserTabOrder(sessionID: pane?.id, projectPath: project)
            entries = entries.enumerated().sorted {
                let lhs = order.priority(sessionID: $0.element.sessionID, projectPath: $0.element.projectPath)
                let rhs = order.priority(sessionID: $1.element.sessionID, projectPath: $1.element.projectPath)
                return (lhs, $0.offset) < (rhs, $1.offset)
            }.map(\.element)
        }
        let tab = store.activeTab
        let openFavorites = Dictionary(
            entries.compactMap { entry in entry.favoriteID.map { ($0, entry) } },
            uniquingKeysWith: { first, _ in first }
        )
        let visibleEntries = current == .all ? entries.filter { $0.favoriteID == nil } : entries
        let favorites: [PCodeBrowserPalette.Favorite] = current == .all ? registry.favorites(in: workspace.activeSpaceID).map { fav in
            let live = openFavorites[fav.id]
            let profile = store.settings.profile(id: fav.profileID)?.name
            let details = [profile, live?.title, live?.url].compactMap { $0 }.filter { !$0.isEmpty }
            return PCodeBrowserPalette.Favorite(
                id: fav.id, title: live?.title.isEmpty == false ? live!.title : fav.title,
                url: fav.url, details: details)
        } : []
        let history = current == .all ? store.history.suggestions(
            for: query, profileID: tab.historyProfileID, limit: PCodeBrowserAddressSuggestions.historyLimit,
            boosts: registry.suggestionBoosts(profileID: tab.historyProfileID, project: project)) : []
        var saved = current == .all ? Self.bookmarkRows(registry: registry, profileID: tab.historyProfileID, project: project) : []
        var commands: [PCodeBrowserPalette.Command] = []
        if current == .all, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saved += Self.savedRows(registry: registry, profileID: tab.historyProfileID)
            commands.append(.library)
            if !tab.isClosed, PCodeBrowserRegistry.safeURL(tab.currentURLString) != nil {
                if project != nil { commands.append(.bookmark(project: true)) }
                commands.append(.bookmark(project: false))
            }
            if !tab.isClosed { commands.append(.toggleMute(muted: tab.isAudioMuted)) }
            commands.append(.showHistory)
            commands += detectedBookmarkLocations.map { .importBookmarks($0) }
            commands += [.importBookmarksFile, .exportBookmarks]
        }
        return PCodeBrowserPalette(
            query: query, mode: current, tabs: visibleEntries.map { PCodeBrowserPalette.Tab($0) },
            favorites: favorites, saved: saved,
            history: history, engine: store.settings.searchEngine, commands: commands)
    }

    static func bookmarkRows(registry: PCodeBrowserRegistry, profileID: UUID, project: String?) -> [PCodeBrowserPalette.Saved] {
        var local: [PCodeBrowserPalette.Saved] = []
        var shared: [PCodeBrowserPalette.Saved] = []
        for item in registry.libraryBookmarks where item.profileID == profileID {
            guard item.projectPath == nil || item.projectPath == project else { continue }
            let details = [item.folder].compactMap { $0 } + item.tags.map { "#" + $0 }
            let row = PCodeBrowserPalette.Saved(source: item.projectPath == nil ? .shared : .project,
                                                id: item.id, title: item.title, url: item.url, details: details)
            if item.projectPath == nil { shared.append(row) } else { local.append(row) }
        }
        return local + shared
    }

    static func savedRows(registry: PCodeBrowserRegistry, profileID: UUID) -> [PCodeBrowserPalette.Saved] {
        typealias Saved = PCodeBrowserPalette.Saved
        let spaces = registry.spaces
        func details(_ folder: String?, _ spaceID: UUID?) -> [String] {
            [folder, spaces.first { $0.id == spaceID }?.name].compactMap { $0 }
        }
        var rows: [Saved] = []
        for pin in registry.dormant where pin.profileID == profileID {
            rows.append(Saved(source: .pin, id: pin.id, title: pin.title, url: pin.url,
                              details: details(pin.folder, pin.spaceID)))
        }
        for tab in registry.closedTabs.reversed() where tab.profileID == profileID {
            rows.append(Saved(source: .recent, id: tab.id, title: tab.customTitle ?? tab.pageTitle ?? "",
                              url: tab.url, details: details(tab.folder, tab.spaceID)))
        }
        for tab in registry.archive where tab.profileID == profileID {
            rows.append(Saved(source: .archive, id: tab.id, title: tab.displayTitle, url: tab.url,
                              details: details(tab.folder, tab.spaceID)))
        }
        return rows
    }

    var body: some View {
        PCodeBrowserPaletteContent(
            mode: mode,
            showsModePicker: pane == nil,
            showsBesideSessionHint: pane == nil && workspace.selectedPane != nil,
            width: pane == nil ? 580 : 440,
            buildPalette: buildPalette,
            onAction: perform,
            dismiss: dismiss
        )
        .task {
            detectedBookmarkLocations = await Task.detached(priority: .utility) {
                PCodeBrowserBookmarkLocation.detected()
            }.value
        }
    }

    private func perform(_ action: PCodeBrowserPalette.Action) {
        let current = store.activeTab
        dismiss()
        switch action {
        case .switchTo(let id, let beside):
            workspace.showBrowserTab(id, beside: beside ? (pane ?? workspace.selectedPane) : pane)
        case .restore(.project, let id), .restore(.shared, let id): workspace.openLibraryBookmark(id)
        case .restore(.pin, let id): workspace.reopenPinnedBrowserTab(id)
        case .restore(.archive, let id): workspace.restoreArchivedBrowserTab(id)
        case .restore(.recent, let id):
            if !workspace.reopenClosedBrowserTab(id: id) { NSSound.beep() }
        case .openFavorite(let id, let newTab):
            workspace.openBrowserFavorite(id, newTab: newTab)
        case .load(let url, newTab: false):
            loadInCurrentTab(current, url: url)
        case .load(let url, newTab: true):
            let assistantScoped = workspace.browserAssistant.isTabScoped(current.id)
            let canReuse: Bool
            if let pane {
                canReuse = pane.browserPreviewID == nil
                    && PCodeBrowserPalette.canReuseBlankTab(
                        current, in: store, registry: registry, isGlobalBrowser: false,
                        hasExplicitProject: false, isAssistantScoped: assistantScoped)
            } else {
                canReuse = (workspace.isGlobalBrowserFullWidth || workspace.globalBrowser.isPoppedOut)
                    && store === workspace.globalBrowserStore
                    && PCodeBrowserPalette.canReuseBlankTab(
                        current, in: store, registry: registry, isGlobalBrowser: true,
                        hasExplicitProject: newTabProject != nil, isAssistantScoped: assistantScoped)
            }
            if canReuse {
                loadInCurrentTab(current, url: url)
            } else {
                newTab(url: url)
            }
        case .ask(let prompt):
            workspace.askBrowserAgent(tabIDs: [current.id], prompt: prompt)
        case .newBlankTab:
            newTab(url: nil)
        case .command(let command):
            run(command, on: current)
        }
    }

    private func run(_ command: PCodeBrowserPalette.Command, on tab: PCodeBrowserTab) {
        switch command {
        case .toggleMute:
            tab.toggleAudioMuted()
        case .library:
            PCodeBrowserHistoryWindow.show(workspace: workspace, profileID: tab.historyProfileID, section: .bookmarks, source: pane?.browserStore)
        case .bookmark(let local):
            let project = pane?.projectPath ?? newTabProject ?? workspace.browserBookmarkProject
            guard !local || project != nil, let url = URL(string: tab.currentURLString),
                  registry.saveBookmark(url: url, title: tab.pageTitle, profileID: tab.historyProfileID,
                                        projectPath: local ? project : nil) != nil else { NSSound.beep(); return }
            PCodeBrowserToast.shared.show(local ? "Bookmarked for this project" : "Bookmarked for all projects")
        case .showHistory:
            PCodeBrowserHistoryWindow.show(workspace: workspace, profileID: tab.historyProfileID, source: pane?.browserStore)
        case .importBookmarks(let location):
            // After the sheet closes, so the alert isn't stacked on a dismissing sheet.
            DispatchQueue.main.async { PCodeBrowserBookmarksController.importBookmarks(from: location) }
        case .importBookmarksFile:
            DispatchQueue.main.async { PCodeBrowserBookmarksController.importHTMLFile() }
        case .exportBookmarks:
            DispatchQueue.main.async { PCodeBrowserBookmarksController.exportBookmarks() }
        }
    }

    private func loadInCurrentTab(_ tab: PCodeBrowserTab, url: URL) {
        tab.open(url)
        registry.refresh()
        workspace.showBrowserTab(tab.id, beside: pane)
    }

    private func newTab(url: URL?) {
        if let newTabProject, pane == nil {
            workspace.newBrowserTab(forProject: newTabProject, url: url)
        } else {
            workspace.newContextualBrowserTab(beside: pane, url: url)
        }
    }
}

/// The palette's interactive sheet body, split out so its keyboard shortcuts and field
/// wiring can be exercised in an `NSWindow` without a full workspace.
@MainActor
struct PCodeBrowserPaletteContent: View {
    let mode: PCodeBrowserPalette.Mode
    let showsModePicker: Bool
    let showsBesideSessionHint: Bool
    let width: CGFloat
    let buildPalette: (_ query: String, _ mode: PCodeBrowserPalette.Mode) -> PCodeBrowserPalette
    let onAction: (PCodeBrowserPalette.Action) -> Void
    let dismiss: () -> Void

    @State private var query = ""
    @State private var chosenMode: PCodeBrowserPalette.Mode?
    @State private var selection: Int?

    private var palette: PCodeBrowserPalette {
        var palette = buildPalette(query, chosenMode ?? mode)
        if let selection { palette.select(selection) }
        return palette
    }

    var body: some View {
        let palette = palette
        let current = chosenMode ?? mode
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PCodeBrowserSearchField(
                    query: Binding(
                        get: { query },
                        set: {
                            if query != $0 {
                                query = $0
                                selection = nil
                            }
                        }
                    ),
                    placeholder: current == .tabs ? "Search open tabs…" : "Search, enter a URL, or ask anything…",
                    move: { delta in
                        var next = self.palette
                        next.move(delta)
                        selection = next.selection
                    },
                    submit: { flags in submit(PCodeBrowserPalette.Modifiers(flags)) },
                    cancel: dismiss)
                // Beside a session it stays a tab list: loads would land in the session's tab.
                if showsModePicker {
                    Picker("Show", selection: Binding(get: { chosenMode ?? mode }, set: { chosenMode = $0; selection = nil })) {
                        Text("All").tag(PCodeBrowserPalette.Mode.all)
                        Text("Tabs").tag(PCodeBrowserPalette.Mode.tabs)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                }
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(palette.items.enumerated()), id: \.offset) { index, item in
                            if let section = item.section,
                               index == 0 || palette.items[index - 1].section != section {
                                Text(section)
                                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 8).padding(.top, index == 0 ? 2 : 8).padding(.bottom, 2)
                            }
                            PaletteRow(item: item, selected: index == palette.selection)
                                .id(index)
                                .onTapGesture {
                                    var picked = self.palette
                                    picked.select(index)
                                    if let action = picked.action(Self.clickModifiers) { onAction(action) }
                                }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: palette.selection) { _, index in
                    if let index { proxy.scrollTo(index) }
                }
            }
            .frame(height: 320)
            Divider()
            HStack(spacing: 14) {
                hint("↩", palette.returnHintLabel)
                if let commandLabel = palette.commandReturnHintLabel {
                    hint("⌘↩", commandLabel)
                }
                if current == .all, !Self.isAsk(palette.selectedItem) { hint("⇧↩", "Ask Agent") }
                if showsBesideSessionHint, palette.selectedItem.map(Self.isTab) == true {
                    hint("⌥↩", "Beside Session")
                }
                Spacer()
                hint("esc", "Close")
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .frame(width: width)
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            // The field editor doesn't see Cmd-Return in a sheet: key equivalents reach these first.
            // Call `submit(_:)` so each shortcut reads `self.palette` at keypress time: SwiftUI
            // reuses a shortcut button's initial closure across body updates, so capturing the
            // local `let palette` snapshot freezes the opening (empty) query.
            Button("") { submit(.command) }.keyboardShortcut(.return, modifiers: .command).hidden()
            Button("") { submit(.option) }.keyboardShortcut(.return, modifiers: .option).hidden()
            Button("") { submit(.shift) }.keyboardShortcut(.return, modifiers: .shift).hidden()
            // Esc also closes once Tab has moved focus off the field.
            Button("", action: dismiss).keyboardShortcut(.cancelAction).hidden()
        }
    }

    private func submit(_ modifiers: PCodeBrowserPalette.Modifiers) {
        guard let action = palette.action(modifiers) else { return }
        onAction(action)
    }

    private static func isTab(_ item: PCodeBrowserPalette.Item) -> Bool {
        if case .tab = item { return true }
        return false
    }

    private static func isAsk(_ item: PCodeBrowserPalette.Item?) -> Bool {
        if case .ask = item { return true }
        return false
    }

    /// A click acts like Return, Cmd-click like Cmd-Return; Shift never turns a click into Ask.
    private static var clickModifiers: PCodeBrowserPalette.Modifiers {
        PCodeBrowserPalette.Modifiers(NSEvent.modifierFlags).subtracting(.shift)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key).font(.system(size: 10.5, weight: .semibold, design: .rounded))
            Text(label)
        }
    }
}

private struct PaletteRow: View {
    let item: PCodeBrowserPalette.Item
    let selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                if let subtitle {
                    Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(actionLabel)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .opacity(selected ? 1 : 0)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 32)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private var icon: String {
        switch item {
        case .tab(let tab): return tab.pinned ? "pin.fill" : "square.on.square"
        case .saved(let row): return row.source.icon
        case .favorite: return "star.fill"
        case .history: return "clock.arrow.circlepath"
        case .open: return "globe"
        case .search: return "magnifyingglass"
        case .ask: return "sparkles"
        case .newBlankTab: return "plus.square.on.square"
        case .command(let command): return command.icon
        }
    }

    private var title: String {
        switch item {
        case .saved(let row): return row.title.isEmpty ? PCodeBrowserHistory.displayURL(row.url) : row.title
        case .tab(let tab): return tab.title.isEmpty ? "New Tab" : tab.title
        case .favorite(let fav): return fav.title.isEmpty ? PCodeBrowserHistory.displayURL(fav.url) : fav.title
        case .history(let entry): return PCodeBrowserAddressSuggestions.Row.history(entry).title
        case .open(let url): return PCodeBrowserAddressSuggestions.Row.open(url).title
        case .search(let query, let engine, let url):
            return PCodeBrowserAddressSuggestions.Row.search(query: query, engineName: engine, url: url).title
        case .ask(let prompt): return "Ask Agent: \u{201C}\(prompt)\u{201D}"
        case .newBlankTab: return "New Blank Tab"
        case .command(let command): return command.title
        }
    }

    private var subtitle: String? {
        switch item {
        case .tab(let tab):
            let url = tab.url.isEmpty ? [] : [PCodeBrowserHistory.displayURL(tab.url)]
            let text = (url + tab.details.prefix(1)).joined(separator: " · ")
            return text.isEmpty ? nil : text
        case .saved(let row):
            return ([PCodeBrowserHistory.displayURL(row.url)] + row.details).joined(separator: " · ")
        case .favorite(let fav):
            return PCodeBrowserHistory.displayURL(fav.url)
        case .history(let entry): return PCodeBrowserHistory.displayURL(entry.url)
        case .ask: return "About the current tab"
        case .command(.showHistory):
            let label = PCodeShortcutStore.shared.label(.browserHistory)
            return label.isEmpty ? nil : label
        case .open, .search, .newBlankTab, .command: return nil
        }
    }

    private var actionLabel: String {
        switch item {
        case .saved(let row): return row.source.action
        case .tab: return "Switch to Tab"
        case .favorite: return "Favourite"
        case .history, .open: return "Open in New Tab"
        case .search: return "Search in New Tab"
        case .ask: return "Ask  ⇧↩"
        case .newBlankTab: return "New Tab"
        case .command: return "Command"
        }
    }
}

/// The field editor normally consumes arrows and Option-Return before SwiftUI sees them.
struct PCodeBrowserSearchField: NSViewRepresentable {
    @Binding var query: String
    var placeholder = "Search tabs, URLs, profiles and sessions"
    let move: (Int) -> Void
    let submit: (NSEvent.ModifierFlags) -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        DispatchQueue.main.async { [weak field] in
            guard let field else { return }
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: PCodeBrowserSearchField

        init(_ parent: PCodeBrowserSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.submit(NSApp.currentEvent?.modifierFlags ?? [])
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
