import Foundation
import Testing
@testable import Ghostty

struct PCodeBrowserNavigatorTests {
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
