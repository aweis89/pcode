import Foundation
import WebKit

/// What the removed built-in browser (`dev/webkit-browser.md`) left on this Mac, and deleting it.
@MainActor
enum OldBrowserData {
    /// Pcode's Application Support folder.
    static var folder: URL? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(bundleID)
    }

    /// Its files in `folder`. Not the one spaces are saved in, which outlives it.
    nonisolated static func files(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter {
            let name = $0.lastPathComponent
            return (name.hasPrefix("browser-") || name.hasPrefix("bitwarden-")) && name != SpaceStore.fileName
        }
    }

    static var exists: Bool { folder.map { !files(in: $0).isEmpty } ?? false }

    /// Deletes every profile's cookies, logins, history, tabs, bookmarks and extensions.
    /// Spaces and the chosen search engine stay. Returns the files that couldn't be deleted.
    static func deleteAll() async -> [URL] {
        // The store in use, or it would write what it read at launch back.
        (WorkspaceController.existing?.workspace.spaceStore ?? SpaceStore()).forgetOldBrowser()
        keepOnlySearchEngine(in: .standard)
        await WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        for id in await WKWebsiteDataStore.allDataStoreIdentifiers {
            try? await WKWebsiteDataStore.remove(forIdentifier: id)
        }
        guard let folder else { return [] }
        return files(in: folder).filter { (try? FileManager.default.removeItem(at: $0)) == nil }
    }

    nonisolated static let settingsKey = "PCodeBrowserSettings"

    nonisolated static func keepOnlySearchEngine(in defaults: UserDefaults) {
        let engine = savedSettings(in: defaults)?["searchEngine"]
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("PCodeBrowser") {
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
