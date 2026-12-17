import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct PCodeSettingsSearchTests {
    typealias Search = PCodeSettingsSearch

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
        for pane in PCodeSettingsPane.allCases {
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
        #expect(Set(rows) == ["agents.guiSandbox.enabled", "agents.guiSandbox.simulator", "agents.guiSandbox.rescue"])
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
        let candidates = [
            here.appendingPathComponent("../PCode"),  // app/macos/Tests -> app/macos/PCode
            here.appendingPathComponent("../../../Sources/Features/PCode"),  // the synced Xcode tree
        ].map(\.standardizedFileURL)
        // In the synced tree, ../PCode is the test directory itself. Look for a source file.
        let sources = try #require(candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("PCodeSettingsSearch.swift").path)
        })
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

    @Test func sandboxFindsBothSandboxes() {
        let hits = ids("sandbox")
        #expect(Array(hits.prefix(2)) == ["general.sandbox", "agents.guiSandbox.enabled"])
        #expect(ids("gui sandbox").first == "agents.guiSandbox.enabled")
        #expect(ids("simulator").first == "agents.guiSandbox.simulator")
    }

    @Test func controlsAndSynonymsFindTheirRowsInEveryPane() {
        let cases: [(String, String)] = [
            ("model access", "general.modelAccess"),
            ("model", "general.conductorModel"),
            ("keep awake", "general.keepAwake"),
            ("code font", "appearance.codeFont"),
            ("text size", "appearance.size"),
            ("dark mode", "appearance.darkTheme"),
            ("streaming", "transcript.pace"),
            ("group tool calls", "transcript.groupTools"),
            ("key bindings", "editor.keyBindings"),
            ("jj", "editor.escape"),
            ("token budget", "agents.tokens"),
            ("quota spill", "agents.advanced.spill"),
            ("pairings", "agents.workerModels"),
            ("keyboard terminal", "shortcuts.showTerminal"),
            ("api key", "profiles.env"),
            ("mcp servers", "profiles.mcp"),
            ("claude login", "profiles.login.claude"),
            ("adblock", "browser.contentBlocking"),
            ("search engine", "browser.searchEngine"),
            ("default browser", "browser.openLinks"),
            ("dock badge", "notifications.badge"),
            ("banner position", "notifications.position"),
            ("lsp go", "languageServers.go"),
        ]
        for (query, expected) in cases {
            #expect(ids(query).first == expected, "\(query) → \(ids(query).prefix(3))")
        }
    }

    @Test func shortcutTiesPreferInAppActionsUnlessSearchingForGlobal() {
        guard PCodeWorkspaceMode.enabled else { return }
        let terminals = ids("keyboard terminal")
        #expect(terminals.first == "shortcuts.showTerminal")
        #expect(terminals.contains("shortcuts.global.terminal"))
        #expect(ids("global terminal").first == "shortcuts.global.terminal")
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
            "notifications.permission", "general.modelAccess", "agents.guiSandbox.enabled", "browser.agentAccess",
        ]))
        // A pane's name lists the pane first.
        for pane in PCodeSettingsPane.allCases {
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
        var sources = PCodeCommandPalette.Sources()
        sources.settings = Search.entries
        let palette = PCodeCommandPalette(query: "sandbox", sources: sources)
        let sandbox = try entry("general.sandbox")
        let gui = try entry("agents.guiSandbox.enabled")
        #expect(palette.items.first == .setting(sandbox))
        #expect(palette.items.contains(.setting(gui)))
        #expect(palette.items.last == .searchContent("sandbox"))
        #expect(palette.action([]) == .openSettings(sandbox))
        #expect(palette.returnHintLabel == "Show Setting")

        // Before typing, `>` lists panes only; a pane still opens as before.
        let scoped = PCodeCommandPalette(query: ">", sources: sources)
        let settings = scoped.items.filter { $0.section == "Settings" }
        #expect(settings == PCodeSettingsPane.groups.flatMap { $0 }.map { .setting(.forPane($0)) })
        let pane = PCodeCommandPalette(query: ">notifications", sources: sources)
        #expect(pane.items.contains(.setting(.forPane(.notifications))))
    }

    // MARK: Navigation

    @Test func navigatorSwitchesPaneRequestsScrollAndHighlights() throws {
        let defaults = try #require(UserDefaults(suiteName: "PCodeSettingsSearchTests.\(UUID())"))
        let navigator = PCodeSettingsNavigator()
        navigator.open(try entry("notifications.sounds"), defaults: defaults)
        #expect(defaults.string(forKey: PCodeSettingsPane.storageKey) == "notifications")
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
        navigator.open(.forPane(.browser), defaults: defaults)
        #expect(defaults.string(forKey: PCodeSettingsPane.storageKey) == "browser")
        #expect(navigator.request == nil && navigator.highlighted == nil)
    }

    /// An animated scroll can finish without moving a covered window's grouped form.
    /// Check its actual viewport, not just the navigator's consumed request.
    @Test func deepLinkScrollsTheShortcutsFormToItsLastAction() async throws {
        let name = "PCodeSettingsSearchTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let navigator = PCodeSettingsNavigator.shared
        navigator.open(try entry("shortcuts.toggleUnread"), defaults: defaults)
        defer { navigator.open(.forPane(.shortcuts), defaults: defaults) }
        let view = NSHostingView(rootView: PCodeSettingsView().defaultAppStorage(defaults))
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
}
