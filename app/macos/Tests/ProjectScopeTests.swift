import Foundation
import Testing
@testable import Pcode

@MainActor
struct ProjectScopeTests {
    private func roundTrip(_ state: BrowserSpacesState) throws -> BrowserSpacesState {
        let data = try JSONEncoder().encode(state.saved)
        return try JSONDecoder().decode(BrowserSpacesState.self, from: data)
    }

    @Test func legacySpacesKeepIdentityAndSeeAllProjects() throws {
        let first = UUID(), second = UUID(), profile = UUID(), favorite = UUID()
        let data = Data("""
        {"spaces":[{"id":"\(first)","name":"One"},
                   {"id":"\(second)","name":"Two","icon":"star","color":"blue","profileID":"\(profile)"}],
         "activeSpaceID":"\(second)","favorites":[{"id":"\(favorite)","url":"https://example.org",
         "profileID":"\(profile)","spaceID":"\(first)"}]}
        """.utf8)
        let state = try JSONDecoder().decode(BrowserSpacesState.self, from: data)
        #expect(state.spaces == [Space(id: first, name: "One"),
                                 Space(id: second, name: "Two", icon: "star", color: .blue, profileID: profile)])
        #expect(state.activeSpaceID == second)
        #expect(state.favorites.first?.spaceID == first)
        #expect(state.spaces.allSatisfy { $0.includesProject("/projects/sample") })
        #expect(try roundTrip(state) == state)
    }

    @Test func movingOnlyChangesSourceAndDestination() throws {
        let root = "/projects/sample"
        let all = Space(name: "All")
        let empty = Space(name: "Empty", projectScope: .explicit([]))
        let other = Space(name: "Other", projectScope: .explicit([root]))
        var state = try roundTrip(BrowserSpacesState(spaces: [all, empty, other]))
        #expect(!state.spaces[1].includesProject(root))
        state.moveProject(root, from: all.id, to: UUID())
        state.moveProject(root, from: all.id, to: all.id)
        #expect(state.spaces[0] == all)
        state.moveProject(root + "/", from: all.id, to: empty.id)
        state = try roundTrip(state)
        #expect(state.spaces.map { $0.includesProject(root) } == [false, true, true])
        #expect(state.spaces[0].includesProject(root + "-other"))
        #expect(state.activeSpaceID == all.id)
        state.addProject(root, to: all.id)
        state.removeProject(root, from: empty.id)
        #expect(try roundTrip(state).spaces == [all, empty, other])
    }

    @Test func exclusionsOverrideRulesAndExplicitAddsRestoreProjects() throws {
        let profile = UUID()
        let scope = ProjectScope(profileIDs: [profile], directories: ["/projects/team/"])
        let space = Space(name: "Team", projectScope: scope)
        var state = BrowserSpacesState(spaces: [space])
        let project = "/projects/team/sample"
        #expect(scope.includesProject(project) { _ in nil })
        #expect(!scope.includesProject("/projects/teamwork") { _ in nil })
        #expect(scope.includesProject("/projects/elsewhere") { _ in profile })
        state.removeProject(project, from: space.id)
        var restored = try roundTrip(state).spaces[0].projectScope
        #expect(!restored.includesProject(project) { _ in profile })
        restored.add(project)
        restored.directories = []
        #expect(restored.includesProject(project) { _ in nil })
    }
}
