import Foundation
import Testing
@testable import Pcode

struct OldBrowserDataTests {
    private func defaults(_ settings: String) throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: "old-browser-\(UUID().uuidString)"))
        defaults.set(Data(settings.utf8), forKey: OldBrowserData.settingsKey)
        return defaults
    }

    @Test func theChosenSearchEngineIsStillUsed() throws {
        let kagi = try defaults(#"{"searchEngine":{"preset":"kagi","customTemplate":""}}"#)
        let template = OldBrowserData.searchTemplate(in: kagi)
        #expect(LiveBrowserAddress.search(for: "a b&c", template: template) == "https://kagi.com/search?q=a%20b%26c")
        let custom = try defaults(#"{"searchEngine":{"preset":"custom","customTemplate":"https://s.test/%s/x"}}"#)
        #expect(OldBrowserData.searchTemplate(in: custom) == "https://s.test/%s/x")
        let unsafe = try defaults(#"{"searchEngine":{"preset":"custom","customTemplate":"javascript:%s"}}"#)
        #expect(OldBrowserData.searchTemplate(in: unsafe) == nil)
        #expect(LiveBrowserAddress.search(for: "a", template: nil) == "https://www.google.com/search?q=a")
    }

    @Test func deletingSettingsKeepsOnlyTheSearchEngine() throws {
        let saved = try defaults(#"{"searchEngine":{"preset":"bing"},"homePage":"https://private.test"}"#)
        saved.set(["x"], forKey: "PCodeBrowserMediaPermissions")
        saved.set(true, forKey: "PCodeOther")
        OldBrowserData.keepOnlySearchEngine(in: saved)
        #expect(OldBrowserData.searchTemplate(in: saved) == "https://www.bing.com/search?q=%s")
        let left = String(decoding: try #require(saved.data(forKey: OldBrowserData.settingsKey)), as: UTF8.self)
        #expect(!left.contains("private.test"))
        #expect(saved.object(forKey: "PCodeBrowserMediaPermissions") == nil)
        #expect(saved.bool(forKey: "PCodeOther"))
    }

    @Test @MainActor func onlyTheOldBrowsersFilesAreFoundAndSpacesSurvive() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("old-browser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["browser-tabs.json", "browser-history", "bitwarden-trials", "composer-catalog"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        let file = folder.appendingPathComponent(SpaceStore.fileName)
        let id = UUID()
        try Data(#"{"spaces":[{"id":"\#(id.uuidString)","name":"Work"}],"bookmarks":["https://private.test"]}"#.utf8)
            .write(to: file)
        #expect(Set(OldBrowserData.files(in: folder).map(\.lastPathComponent))
            == ["browser-tabs.json", "browser-history", "bitwarden-trials"])

        SpaceStore(file: file).forgetOldBrowser()
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("private.test"))
        #expect(SpaceStore(file: file).spaces.map(\.id) == [id])
    }
}
