import Foundation

/// What the removed built-in browser (`dev/webkit-browser.md`) left on this Mac, and deleting it.
///
/// Its WebKit folders are deleted as files, not through WebKit: nothing in the app opens a web
/// view any more, and asking WebKit would start it and write the folders again.
@MainActor
enum OldBrowserData {
    /// The folders Pcode's old browser wrote to.
    struct Places: Sendable {
        let library: URL
        /// pcode's state folder.
        let state: URL
        let bundleID: String

        static var current: Places? {
            guard let bundleID = Bundle.main.bundleIdentifier,
                  let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
            let base = ProcessInfo.processInfo.environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
                ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
            let state = URL(fileURLWithPath: (base as NSString).expandingTildeInPath).appendingPathComponent("pcode")
            return Places(library: library, state: state, bundleID: bundleID)
        }

        var support: URL { library.appendingPathComponent("Application Support/\(bundleID)") }
        var webKit: URL { library.appendingPathComponent("WebKit/\(bundleID)") }

        /// Everything it left that is still here. Not the file spaces are saved in, which outlives it.
        var leftovers: [URL] {
            matching(["browser-", "bitwarden-"], in: support).filter { $0.lastPathComponent != SpaceStore.fileName }
                // Tabs' cookies and logins, then extension storage, for every profile.
                + matching([bundleID], in: library.appendingPathComponent("WebKit")).filter { $0.lastPathComponent == bundleID }
                + matching(["WebKit"], in: library.appendingPathComponent("Caches/\(bundleID)"))
                + matching(["\(bundleID).binarycookies"], in: library.appendingPathComponent("HTTPStorages"))
                + matching(["bitwarden-profile-"], in: library.appendingPathComponent("Preferences"))
                + matching(["browser-extensions.log"], in: library.appendingPathComponent("Logs/\(bundleID)"))
                + matching(["browser-assistant", "browser-workflows."], in: state)
        }

        private func matching(_ prefixes: [String], in folder: URL) -> [URL] {
            let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            return items.filter { item in prefixes.contains { item.lastPathComponent.hasPrefix($0) } }
        }

        /// Returns what couldn't be deleted.
        func delete() -> [URL] {
            for item in leftovers {
                // Or the preferences service would write the file back.
                if item.lastPathComponent.hasPrefix("bitwarden-profile-") {
                    UserDefaults.standard.removePersistentDomain(forName: item.deletingPathExtension().lastPathComponent)
                }
                try? FileManager.default.removeItem(at: item)
            }
            return leftovers
        }

        /// Deletes one profile's cookies, logins, history and extension storage.
        func delete(profile id: UUID) {
            let stores = ["WebsiteDataStore", "WebExtensions"].flatMap { folder in
                [id.uuidString, id.uuidString.lowercased()].map { webKit.appendingPathComponent("\(folder)/\($0)") }
            }
            let history = ["browser-history", "browser-history/agent"].map {
                support.appendingPathComponent("\($0)/\(id.uuidString).json")
            }
            for item in stores + history { try? FileManager.default.removeItem(at: item) }
        }
    }

    private static var spaces: SpaceStore { WorkspaceController.existing?.workspace.spaceStore ?? SpaceStore() }

    static var exists: Bool { Places.current.map { !$0.leftovers.isEmpty } == true || spaces.holdsOldBrowser }

    /// Deletes every profile's cookies, logins, history, tabs, bookmarks, extensions and
    /// assistant conversations. Spaces and the chosen search engine stay. Returns the names of
    /// what couldn't be deleted.
    static func deleteAll() async -> [String] {
        // The store in use, or it would write what it read at launch back.
        let kept = spaces.forgetOldBrowser() ? [] : [SpaceStore.fileName]
        keepOnlySearchEngine(in: .standard)
        guard let places = Places.current else { return kept }
        return kept + (await Task.detached { places.delete() }.value).map(\.lastPathComponent)
    }

    nonisolated static let settingsKey = "PCodeBrowserSettings"

    nonisolated static func keepOnlySearchEngine(in defaults: UserDefaults) {
        let engine = savedSettings(in: defaults)?["searchEngine"]
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("PCodeBrowser")
            || key.hasPrefix("BitwardenProfile") || key == "BitwardenWebsiteProfile" || key == "browser.pageZoom" {
            defaults.removeObject(forKey: key)
        }
        if let engine, let data = try? JSONSerialization.data(withJSONObject: ["searchEngine": engine]) {
            defaults.set(data, forKey: settingsKey)
        }
    }

    /// The search address chosen for the old browser, with `%s` where the words go. The
    /// browser still uses it, so nobody who picked another engine is moved to Google.
    nonisolated static func searchTemplate(in defaults: UserDefaults = .standard) -> String? {
        guard let engine = savedSettings(in: defaults)?["searchEngine"] as? [String: Any] else { return nil }
        switch engine["preset"] as? String {
        case "duckDuckGo": return "https://duckduckgo.com/?q=%s"
        case "bing": return "https://www.bing.com/search?q=%s"
        case "kagi": return "https://kagi.com/search?q=%s"
        case "custom":
            let custom = (engine["customTemplate"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard custom.contains("%s"), custom.hasPrefix("https://") || custom.hasPrefix("http://") else { return nil }
            return custom
        default: return nil
        }
    }

    private nonisolated static func savedSettings(in defaults: UserDefaults) -> [String: Any]? {
        guard let data = defaults.data(forKey: settingsKey) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
