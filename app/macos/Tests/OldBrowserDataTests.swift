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

    @Test @MainActor func deletingTakesEveryLeftoverAndNothingElse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("old-browser-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let places = OldBrowserData.Places(
            library: root.appendingPathComponent("Library"), state: root.appendingPathComponent("state"), bundleID: "app.test")
        func write(_ path: String, _ text: String = "x") throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }
        let work = UUID(), home = UUID(), space = UUID()
        let old = try [
            "Library/Application Support/app.test/browser-tabs.json",
            "Library/Application Support/app.test/browser-history/\(work.uuidString).json",
            "Library/Application Support/app.test/bitwarden-trials/a/b",
            "Library/WebKit/app.test/WebsiteDataStore/\(work.uuidString.lowercased())/Cookies/c",
            "Library/WebKit/app.test/WebsiteDataStore/\(home.uuidString.lowercased())/Cookies/c",
            "Library/WebKit/app.test/WebExtensions/\(work.uuidString)/s",
            "Library/Caches/app.test/WebKit/NetworkCache/n",
            "Library/HTTPStorages/app.test.binarycookies",
            "Library/Logs/app.test/browser-extensions.log.1",
            "state/browser-assistant/conversations/c.json",
            "state/browser-workflows.key",
        ].map { try write($0) }
        let kept = try [
            "Library/Application Support/app.test/composer-catalog",
            "Library/WebKit/app.test.other/WebsiteData/w",
            "Library/Caches/app.test/session-index.json",
            "Library/HTTPStorages/app.test.other.binarycookies",
            "Library/Logs/app.test/hangs/h",
            "state/live-browser-logins/p",
            "state/sessions/s",
        ].map { try write($0) }
        let spaces = try write(
            "Library/Application Support/app.test/\(SpaceStore.fileName)",
            #"{"spaces":[{"id":"\#(space.uuidString)","name":"Work"}],"bookmarks":["https://private.test"]}"#)
        func here(_ urls: [URL]) -> [String] {
            urls.filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.path)
        }

        places.delete(profile: work)
        #expect(here(old).allSatisfy { !$0.lowercased().contains(work.uuidString.lowercased()) })
        #expect(here(old).count == old.count - 3)

        #expect(places.delete().isEmpty)
        #expect(here(old).isEmpty)
        #expect(here(kept).count == kept.count)

        let store = SpaceStore(file: spaces)
        #expect(store.holdsOldBrowser && store.forgetOldBrowser() && !store.holdsOldBrowser)
        #expect(!String(decoding: try Data(contentsOf: spaces), as: UTF8.self).contains("private.test"))
        #expect(SpaceStore(file: spaces).spaces.map(\.id) == [space])
    }

    @Test @MainActor func whatCannotBeDeletedIsReported() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("old-browser-\(UUID().uuidString)")
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data().write(to: state.appendingPathComponent("browser-workflows.key"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
            try? FileManager.default.removeItem(at: root)
        }
        let places = OldBrowserData.Places(library: root, state: state, bundleID: "app.test")
        #expect(places.delete().map(\.lastPathComponent) == ["browser-workflows.key"])
    }

    @Test @MainActor func anUnreadableSpacesFileIsKept() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("spaces-\(UUID().uuidString).json")
        let copy = file.appendingPathExtension("unreadable")
        defer { [file, copy].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("{broken".utf8).write(to: file)
        SpaceStore(file: file).add(name: "New")
        #expect(try String(contentsOf: copy, encoding: .utf8) == "{broken")
    }
}
