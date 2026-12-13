import Foundation
import Testing
@testable import Ghostty

struct PCodeBrowserNavigatorTests {
    @Test
    func foldersUseSessionsOrderNamesAndInactiveTags() throws {
        let json = """
        {"id":"s","workspace":"/live","updated":"2026-01-01T00:00:00+00:00","title":"s","turns":1}
        """
        let info = try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
        let home = PCodeWorkspace.normalizePath(NSHomeDirectory())
        let groups = [
            PCodeProjectGroup(path: "/tagged", openPanes: [], recentSessions: []),
            PCodeProjectGroup(path: "/live", openPanes: [], dormantSessions: [info], recentSessions: []),
            PCodeProjectGroup(path: home, openPanes: [], recentSessions: []),
        ]
        let tree = PCodeBrowserProjectTree(groups: groups, assigned: ["/extra"], current: nil,
                                           populated: [], showAll: true, searching: false,
                                           tag: { $0 == "/tagged" ? "Work" : nil })
        #expect(tree.active == ["/live"])
        #expect(tree.inactive == [.init(tag: nil, paths: [home, "/extra"]), .init(tag: "Work", paths: ["/tagged"])])
        #expect(tree.targets == ["/live", home, "/extra", "/tagged"])
        #expect(tree.name(home) == "~")
        #expect(tree.name(nil) == "Unsorted")
    }

    @Test
    func currentSurvivesEmptyFilteringButSearchOnlyShowsMatches() {
        let empty = PCodeProjectGroup(path: "/empty", openPanes: [], recentSessions: [])
        func tree(searching: Bool) -> PCodeBrowserProjectTree {
            PCodeBrowserProjectTree(groups: [empty], assigned: ["/hit"], current: "/current",
                                    populated: ["/hit"], showAll: searching, searching: searching, tag: { _ in nil })
        }
        #expect(tree(searching: false).inactive.flatMap(\.paths) == ["/hit", "/current"])
        #expect(tree(searching: true).inactive.flatMap(\.paths) == ["/hit"])
        #expect(tree(searching: true).targets == ["/empty", "/hit", "/current"])
    }

    @Test
    func revealOpensOnlyTheSelectedBranchAndFollowsAnEmptyProjectOnRequest() {
        let tree = PCodeBrowserProjectTree(groups: [], assigned: ["/old"], current: "/current",
                                           populated: ["/old"], showAll: false, searching: false, tag: { _ in nil })
        var state = PCodeBrowserProjectTree.Disclosure(collapsed: [nil, "/old", "/current"], inactiveCollapsed: true)
        state.reveal(nil, in: tree)
        #expect(state.inactiveCollapsed)
        #expect(!state.collapsed.contains(nil))
        state.reveal("/current", in: tree)
        #expect(!state.inactiveCollapsed)
        #expect(state.collapsed == ["/old"])

        let old = PCodeBrowserProjectTree.Selection(id: UUID(), path: "/old", pinned: false, revealID: UUID())
        let follow = PCodeBrowserProjectTree.Selection(id: old.id, path: old.path, pinned: false, revealID: UUID())
        #expect(old.folderToFollow(from: old, current: "/current") == nil)
        #expect(follow.folderToFollow(from: old, current: "/current") == "/current")
        #expect(follow.folderToFollow(from: old, current: "/old") == nil)
    }

    @Test
    func switcherPrioritizesSessionThenProjectWithoutPromotingUnassignedTabs() {
        let session = UUID()
        let order = PCodeBrowserTabOrder(sessionID: session, projectPath: "/project")
        let sameSession = order.priority(sessionID: session, projectPath: nil)
        let sameProject = order.priority(sessionID: UUID(), projectPath: "/project")
        let other = order.priority(sessionID: UUID(), projectPath: "/elsewhere")
        #expect(sameSession < sameProject)
        #expect(sameProject < other)
        #expect(order.priority(sessionID: nil, projectPath: nil) == other)
    }

    @Test
    func projectTargetsKeepEmptyProjectsAndAppendUnknownAssignmentsOnce() {
        let paths = PCodeBrowserTabOrder.projects(["/empty", "/second"], including: ["/third", "/second", "/third"])
        #expect(paths == ["/empty", "/second", "/third"])
    }
}
