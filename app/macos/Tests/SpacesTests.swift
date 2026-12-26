import Foundation
import Testing
@testable import Pcode

@MainActor
struct SpacesTests {
    private func file(_ json: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spaces-\(UUID()).json")
        try Data(json.utf8).write(to: url)
        return url
    }

    /// The file is the one the built-in browser kept its favourites and archive in.
    @Test func savedSpacesLoadAndTheBrowsersSharedDataIsLeftAlone() throws {
        let first = UUID(), second = UUID(), profile = UUID()
        let url = try file("""
        {"spaces":[{"id":"\(first)","name":"One"},{"name":"no id"},
                   {"id":"\(second)","name":"Two","icon":"star","color":"blue","profileID":"\(profile)"}],
         "activeSpaceID":"\(second)","favorites":[{"url":"https://example.org"}],"archive":[{"n":1}]}
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SpaceStore(file: url)
        #expect(store.spaces == [Space(id: first, name: "One"),
                                 Space(id: second, name: "Two", icon: "star", color: .blue, profileID: profile)])
        #expect(store.activeSpaceID == second)
        #expect(store.spaces.allSatisfy { $0.includesProject("/projects/sample") })

        store.update(first) { $0.name = "  Home " }
        store.select(first)
        let again = SpaceStore(file: url)
        #expect(again.spaces == store.spaces && again.activeSpace.name == "Home")
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect((saved["favorites"] as? [[String: String]]) == [["url": "https://example.org"]])
        #expect((saved["archive"] as? [[String: Int]]) == [["n": 1]])
    }

    @Test func thereIsAlwaysAnActiveSpace() {
        let store = SpaceStore(file: nil)
        let only = store.activeSpaceID
        store.delete(only)
        #expect(store.spaces.map(\.id) == [only])
        #expect(store.adjacent(1) == nil && store.heir(of: only) == nil)
        let work = store.add(name: "Work")
        #expect(store.activeSpaceID == work.id && store.adjacent(1)?.id == only)
        store.select(UUID())
        #expect(store.activeSpaceID == work.id)
        store.delete(work.id)
        #expect(store.activeSpaceID == only)
    }

    @Test func exclusionsOverrideRulesAndExplicitAddsRestoreProjects() {
        let profile = UUID(), project = "/projects/team/sample"
        var scope = ProjectScope(profileIDs: [profile], directories: ["/projects/team/"])
        #expect(scope.includesProject(project) { _ in nil })
        #expect(!scope.includesProject("/projects/teamwork") { _ in nil })
        #expect(scope.includesProject("/projects/elsewhere") { _ in profile })
        scope.remove(project)
        #expect(!scope.includesProject(project) { _ in profile })
        scope.add(project)
        scope.directories = []
        #expect(scope.includesProject(project) { _ in nil })
    }
}
