import AppKit
import SwiftUI
import Testing
@testable import Pcode

@MainActor
struct SettingsSearchTests {
    typealias Search = SettingsSearch

    private func ids(_ query: String) -> [String] {
        Search.results(for: query, in: Search.entries).map(\.id)
    }

    private func entry(_ id: String) throws -> Search.Entry {
        try #require(Search.entry(id: id))
    }

    // MARK: Index

    @Test func everyPaneIsListedWithItsOwnRows() {
        let entries = Search.entries
        #expect(Set(entries.map(\.id)).count == entries.count, "entry ids must be unique")
        for pane in SettingsPane.allCases {
            #expect(entries.contains(Search.Entry.forPane(pane)))
            let rows = entries.filter { $0.pane == pane && $0.anchor != nil }
            #expect(!rows.isEmpty, "\(pane) has no searchable rows")
            for row in rows {
                #expect(row.anchor!.hasPrefix(pane.rawValue + "."), "\(row.id) should start with its pane")
            }
        }
    }

    /// The Agents pane tags its GUI Sandbox section `agents.guiSandbox`; rows sit under it, never on it.
    @Test func guiSandboxRowsNestUnderTheAgentsSectionAnchor() throws {
        #expect(Search.entry(id: "agents.guiSandbox") == nil)
        let rows = Search.entries.compactMap(\.anchor).filter { Search.anchor($0, isWithin: "agents.guiSandbox") }
        #expect(Set(rows) == [
            "agents.guiSandbox.access", "agents.guiSandbox.apps", "agents.guiSandbox.simulator", "agents.guiSandbox.rescue",
        ])
    }

    @Test func entryIdsResolvePanesAndRows() throws {
        #expect(try entry("general.sandbox").pane == .general)
        #expect(try entry("profiles").anchor == nil)
        #expect(try entry("general.sandbox").location == "General › Sessions")
    }

    /// Every literal `.settingsAnchor("…")` in the panes is indexed, and every indexed literal anchor
    /// is drawn somewhere, so a renamed or removed row can't leave a dead search hit.
    @Test func paneAnchorsAndIndexAgree() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let sources = here.appendingPathComponent("../Sources").standardizedFileURL  // app/macos/Tests -> app/macos/Sources
        #expect(FileManager.default.fileExists(atPath: sources.appendingPathComponent("SettingsSearch.swift").path))
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        let pattern = try NSRegularExpression(pattern: #"\.settingsAnchor\("([^"\\]+)"\)"#)
        var used: Set<String> = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { used.insert(String(text[range])) }
            }
        }
        let indexed = Set(Search.entries.compactMap(\.anchor).filter { anchor in
            !Search.Anchor.dynamicPrefixes.contains { anchor.hasPrefix($0) }
        })
        #expect(!used.isEmpty)
        #expect(used.subtracting(indexed).isEmpty, "anchored but not indexed: \(used.subtracting(indexed).sorted())")
        #expect(indexed.subtracting(used).isEmpty, "indexed but never anchored: \(indexed.subtracting(used).sorted())")
    }

    // MARK: Ranking

    @Test func titleStartsAndWholeWordsBeatLaterPrefixesAndKeywords() throws {
        for query in ["fol", "fold", "Fold settings"] {
            let hits = ids(query)
            #expect(hits.first == "transcript.foldFinishedWork")
            let fade = try #require(hits.firstIndex(of: "transcript.foldSummaryFade"))
            let keyword = try #require(hits.firstIndex(of: "transcript.groupTools"))
            #expect(fade < keyword)
        }
        let rows = [Search.Entry(.transcript, "partial", "Call folds"),
                    Search.Entry(.transcript, "whole", "Call fold")]
        #expect(Search.results(for: "fold", in: rows).first?.id == "whole")
        let servers = [Search.Entry.forPane(.browser), try entry("profiles.mcp")]
        #expect(Search.results(for: "ser", in: servers).first?.id == "profiles.mcp")
    }

    @Test func searchTitlesWrapAtSidebarWidth() {
        func height(_ title: String) -> CGFloat {
            let row = SettingsSearchResultRow(entry: Search.Entry(.transcript, "row", title, in: "Layout"))
            return NSHostingView(rootView: row.frame(width: 170)).fittingSize.height
        }
        let title = "Cross-fade the summary as a call folds in"
        #expect(height(title) > height("Fold"))
        #expect(height(String(repeating: title, count: 3)) == height(String(repeating: title, count: 6)))
    }

    @Test func sandboxFindsBothSandboxes() {
        let hits = ids("sandbox")
        #expect(Array(hits.prefix(2)) == ["general.sandbox", "agents.guiSandbox.access"])
        #expect(ids("gui sandbox").first == "agents.guiSandbox.access")
        #expect(ids("simulator").first == "agents.guiSandbox.simulator")
    }

    @Test func controlsAndSynonymsFindTheirRowsInEveryPane() {
        let cases: [(String, String)] = [
            ("model access", "general.modelAccess"),
            ("model", "providers.defaultModel"),
            ("conductor model", "general.conductorModel"),
            ("keep awake", "general.keepAwake"),
            ("code font", "appearance.codeFont"),
            ("text size", "appearance.size"),
            ("dark mode", "appearance.windowAppearance"),
            ("scrollback", "appearance.ghosttyConfig"),
            ("light colors", "appearance.lightColors"),
            ("dark colors", "appearance.darkColors"),
            ("dark background", "appearance.darkColors"),
            ("streaming", "transcript.pace"),
            ("group tool calls", "transcript.groupTools"),
            ("key bindings", "editor.keyBindings"),
            ("jj", "editor.escape"),
            ("token budget", "agents.tokens"),
            ("quota spill", "agents.advanced.spill"),
            ("worker effort", "agents.workerModels"),
            ("keyboard conductor", "shortcuts.toggleConductor"),
            ("api key", "providers.apiKeys"),
            ("mcp servers", "profiles.mcp"),
            ("approve memory", "memory.saving"),
            ("delete memory", "memory.lessons"),
            ("claude login", "providers.provider.claude"),
            ("openrouter", "providers.apiKeys"),
            ("default model", "providers.defaultModel"),
            ("dock badge", "notifications.badge"),
            ("banner position", "notifications.position"),
            ("lsp go", "languageServers.go"),
        ]
        for (query, expected) in cases {
            #expect(ids(query).first == expected, "\(query) → \(ids(query).prefix(3))")
        }
    }

    @Test func shortcutTiesPreferInAppActionsUnlessSearchingForGlobal() {
        guard WorkspaceMode.enabled else { return }
        let was = ExtensionStore.shared.isAdded(.terminal)
        defer { ExtensionStore.shared.set(.terminal, added: was) }
        ExtensionStore.shared.set(.terminal, added: true)
        let terminals = ids("keyboard terminal")
        #expect(terminals.first == "shortcuts.showTerminal")
        #expect(terminals.contains("shortcuts.global.terminal"))
        #expect(ids("global terminal").first == "shortcuts.global.terminal")
        // Without the page there is nothing to set.
        ExtensionStore.shared.set(.terminal, added: false)
        #expect(!ids("terminal").contains { $0 == "shortcuts.showTerminal" || $0 == "shortcuts.global.terminal" })
    }

    @Test func naturalPhrasingMatches() {
        // Plurals and filler words ("settings for …") still find the rows.
        for query in ["fonts", "font settings", "settings for fonts"] {
            let hits = ids(query)
            #expect(hits.contains("appearance.codeFont") && hits.contains("appearance.proseFont"), "\(query)")
        }
        #expect(ids("notification sounds").contains("notifications.sounds"))
        let permissions = Set(ids("permissions"))
        #expect(permissions.isSuperset(of: [
            "notifications.permission", "general.modelAccess", "agents.guiSandbox.access",
        ]))
        // A pane's name lists the pane first.
        for pane in SettingsPane.allCases {
            #expect(ids(pane.title).first == pane.rawValue, "\(pane.title)")
        }
    }

    @Test func searchTermsDropFillerAndPlurals() {
        #expect(Search.searchTerms(["settings", "for", "fonts"]) == ["font"])
        #expect(Search.searchTerms(["address"]) == ["address"])
        #expect(Search.searchTerms(["settings"]) == ["setting"])
        #expect(Search.results(for: "   ", in: Search.entries).isEmpty)
        #expect(Search.results(for: "zzqx", in: Search.entries).isEmpty)
    }

    // MARK: Palette

    @Test func paletteListsSettingRowsAndOpensThem() throws {
        var sources = CommandPalette.Sources()
        sources.settings = Search.entries
        let palette = CommandPalette(query: "sandbox", sources: sources)
        let sandbox = try entry("general.sandbox")
        let gui = try entry("agents.guiSandbox.access")
        #expect(palette.items.first == .setting(sandbox))
        #expect(palette.items.contains(.setting(gui)))
        #expect(palette.items.last == .searchContent("sandbox"))
        #expect(palette.action([]) == .openSettings(sandbox))
        #expect(palette.returnHintLabel == "Show Setting")

        // Before typing, `>` lists panes only; a pane still opens as before.
        let scoped = CommandPalette(query: ">", sources: sources)
        let settings = scoped.items.filter { $0.section == "Settings" }
        #expect(settings == SettingsPane.groups.flatMap { $0 }.map { .setting(.forPane($0)) })
        let pane = CommandPalette(query: ">notifications", sources: sources)
        #expect(pane.items.contains(.setting(.forPane(.notifications))))
    }

    // MARK: Navigation

    @Test func searchRevealsFirstMatchAndFollowsArrowsClicksAndReturn() throws {
        let name = "PCodeSettingsSearchTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let navigator = SettingsNavigator()
        navigator.open(.forPane(.languageServers), defaults: defaults)
        let results = Search.results(for: "fold", in: Search.entries)
        try #require(results.count >= 2)
        var selection = SettingsResultSelection()
        func select(_ action: SettingsResultSelection.Action, expecting row: Search.Entry) {
            let previous = navigator.request
            selection.apply(action, results: results, changes: nil) { navigator.open($0, defaults: defaults) }
            #expect(selection.id == row.id)
            #expect(defaults.string(forKey: SettingsPane.storageKey) == row.pane.rawValue)
            #expect(navigator.request?.anchor == row.anchor)
            #expect(navigator.request != previous)
        }
        select(.first, expecting: results[0])
        select(.move(1), expecting: results[1])
        select(.pick(results[0].id), expecting: results[0])
        select(.submit, expecting: results[0])
    }

    @Test func changedFilterRevealsOnlyVisibleMatchesAndRestoresSearch() throws {
        let results = Search.results(for: "fold", in: Search.entries)
        try #require(results.count >= 2)
        let changes = [results[1], results[0]].map {
            SettingsChange(entry: $0, title: $0.title, value: "On", defaultValue: "Off")
        }
        var selection = SettingsResultSelection()
        var opened: [Search.Entry] = []
        func select(_ action: SettingsResultSelection.Action, in visible: [SettingsChange]?) {
            selection.apply(action, results: results, changes: visible) { opened.append($0) }
        }
        select(.first, in: changes)
        #expect(selection.id == changes[0].id)
        select(.move(-1), in: changes)
        #expect(selection.id == changes[1].id)
        select(.pick(changes[0].id), in: changes)
        select(.first, in: [])
        #expect(selection.id == nil)
        select(.submit, in: [])
        select(.first, in: nil)
        #expect(selection.id == results[0].id)
        #expect(opened == [results[1], results[0], results[1], results[0]])
    }

    @Test func navigatorSwitchesPaneRequestsScrollAndHighlights() throws {
        let defaults = try #require(UserDefaults(suiteName: "PCodeSettingsSearchTests.\(UUID())"))
        let navigator = SettingsNavigator()
        navigator.open(try entry("notifications.sounds"), defaults: defaults)
        #expect(defaults.string(forKey: SettingsPane.storageKey) == "notifications")
        let request = try #require(navigator.request)
        #expect(request.anchor == "notifications.sounds")
        #expect(navigator.highlighted == "notifications.sounds")
        #expect(navigator.targets(disclosure: "notifications"))
        #expect(!navigator.targets(disclosure: "notifications.sound"))

        // The same row again is a fresh request, so it scrolls and flashes again.
        navigator.open(try entry("notifications.sounds"), defaults: defaults)
        #expect(navigator.request != request)
        navigator.finish(request)
        #expect(navigator.request != nil, "a stale request must not clear a newer one")
        navigator.finish(try #require(navigator.request))
        #expect(navigator.request == nil)
        #expect(navigator.highlighted == "notifications.sounds", "the highlight outlives the scroll")

        // A pane opens at its top.
        navigator.open(.forPane(.agents), defaults: defaults)
        #expect(defaults.string(forKey: SettingsPane.storageKey) == "agents")
        #expect(navigator.request == nil && navigator.highlighted == nil)
    }

    /// An animated scroll can finish without moving a covered window's grouped form.
    /// Check its actual viewport, not just the navigator's consumed request.
    @Test func deepLinkScrollsTheShortcutsFormToItsLastAction() async throws {
        let name = "PCodeSettingsSearchTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let navigator = SettingsNavigator.shared
        navigator.open(try entry("shortcuts.toggleUnread"), defaults: defaults)
        defer { navigator.open(.forPane(.shortcuts), defaults: defaults) }
        let view = NSHostingView(rootView: SettingsView().defaultAppStorage(defaults))
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 780, height: 440),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        for _ in 0..<100 where navigator.request != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(navigator.request == nil)
        view.layoutSubtreeIfNeeded()
        func detailScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 400 { return scroll }
            for child in view.subviews {
                if let scroll = detailScroll(in: child) { return scroll }
            }
            return nil
        }
        let scroll = try #require(detailScroll(in: view))
        let document = try #require(scroll.documentView)
        #expect(document.bounds.height > scroll.bounds.height * 2)
        #expect(scroll.documentVisibleRect.maxY >= document.bounds.maxY - 2)
    }

    @Test func disclosureKeysClaimTheirPrefixOnly() {
        #expect(Search.anchor("agents.advanced.quota", isWithin: "agents.advanced"))
        #expect(Search.anchor("agents.advanced", isWithin: "agents.advanced"))
        #expect(!Search.anchor("agents.advancedLimits", isWithin: "agents.advanced"))
    }

    @Test func conductorProfileAndEffectTuningAreSearchable() throws {
        let profile = try entry("general.conductorProfile")
        #expect(profile.pane == .general)
        #expect(profile.title == "Conductor profile")
        #expect(profile.section == "Conductor")
        #expect(ids("conductor profile").first == "general.conductorProfile")

        let expectedTuning: [(String, String)] = [
            ("transcript.effectEdgeWidth", "Edge width"),
            ("transcript.effectBlur", "Blur"),
            ("transcript.effectRise", "Rise"),
            ("transcript.effectTint", "Tint"),
        ]
        for (anchor, title) in expectedTuning {
            let item = try entry(anchor)
            #expect(item.pane == .transcript)
            #expect(item.title == title)
            #expect(item.section == "Effect Tuning")
        }
        #expect(ids("edge width").first == "transcript.effectEdgeWidth")
        let tuningHits = Set(ids("effect tuning"))
        for (anchor, _) in expectedTuning {
            #expect(tuningHits.contains(anchor))
        }
        #expect(ids("blur").contains("transcript.effectBlur"))
        #expect(ids("rise").contains("transcript.effectRise"))
        #expect(ids("tint").contains("transcript.effectTint"))
    }
}
