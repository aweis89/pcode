import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeProjectScopeTests {
    private func roundTrip(_ state: PCodeBrowserSpacesState) throws -> PCodeBrowserSpacesState {
        let data = try JSONEncoder().encode(state.saved)
        return try JSONDecoder().decode(PCodeBrowserSpacesState.self, from: data)
    }

    @Test func legacySpacesKeepIdentityAndSeeAllProjects() throws {
        let first = UUID(), second = UUID(), profile = UUID(), favorite = UUID()
        let data = Data("""
        {"spaces":[{"id":"\(first)","name":"One"},
                   {"id":"\(second)","name":"Two","icon":"star","color":"blue","profileID":"\(profile)"}],
         "activeSpaceID":"\(second)","favorites":[{"id":"\(favorite)","url":"https://example.org",
         "profileID":"\(profile)","spaceID":"\(first)"}]}
        """.utf8)
        let state = try JSONDecoder().decode(PCodeBrowserSpacesState.self, from: data)
        #expect(state.spaces == [PCodeSpace(id: first, name: "One"),
                                 PCodeSpace(id: second, name: "Two", icon: "star", color: .blue, profileID: profile)])
        #expect(state.activeSpaceID == second)
        #expect(state.favorites.first?.spaceID == first)
        #expect(state.spaces.allSatisfy { $0.includesProject("/projects/sample") })
        #expect(try roundTrip(state) == state)
    }

    @Test func movingOnlyChangesSourceAndDestination() throws {
        let root = "/projects/sample"
        let all = PCodeSpace(name: "All")
        let empty = PCodeSpace(name: "Empty", projectScope: .explicit([]))
        let other = PCodeSpace(name: "Other", projectScope: .explicit([root]))
        var state = try roundTrip(PCodeBrowserSpacesState(spaces: [all, empty, other]))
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
        let scope = PCodeProjectScope(profileIDs: [profile], directories: ["/projects/team/"])
        let space = PCodeSpace(name: "Team", projectScope: scope)
        var state = PCodeBrowserSpacesState(spaces: [space])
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
