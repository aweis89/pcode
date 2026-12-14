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

    @MainActor
    @Test
    func tabListOrdersLooseFoldersAndSessionsAndSkipsCollapsedGroups() {
        let store = PCodeInspectorBrowserStore(supportsAgent: false, settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { store.teardown() }
        let tab = store.activeTab
        func makeEntry(
            title: String,
            sessionID: UUID? = nil,
            sessionName: String? = nil,
            projectPath: String? = nil,
            folder: String? = nil,
            order: Int
        ) -> PCodeBrowserEntry {
            PCodeBrowserEntry(
                id: UUID(), tab: tab, store: store, title: title, url: "https://example.com",
                profileName: "Default", projectPath: projectPath, sessionID: sessionID,
                sessionName: sessionName, pinned: false, folder: folder, order: order)
        }

        let sessionA = UUID()
        let sessionB = UUID()
        let looseOld = makeEntry(title: "Old", order: 1)
        let looseNew = makeEntry(title: "New", order: 5)
        let folderB = makeEntry(title: "Beta", folder: "Beta", order: 2)
        let folderA = makeEntry(title: "Alpha", sessionID: sessionA, sessionName: "Research",
                                projectPath: "/repo", folder: "Alpha", order: 4)
        let sessionATab = makeEntry(title: "Session A", sessionID: sessionA, sessionName: "Research",
                                    projectPath: "/repo", order: 3)
        let sessionBTab = makeEntry(title: "Session B", sessionID: sessionB, sessionName: "Deploy",
                                    projectPath: "/ops", order: 6)

        let list = PCodeBrowserTabList([looseOld, folderB, sessionATab, folderA, looseNew, sessionBTab])
        #expect(list.loose.map(\.id) == [looseNew.id, looseOld.id])
        #expect(list.folders.map(\.name) == ["Alpha", "Beta"])
        #expect(list.folders[0].entries.map(\.id) == [folderA.id])
        #expect(list.folders[1].entries.map(\.id) == [folderB.id])
        #expect(list.sessions.map(\.name) == ["Deploy", "Research"])
        #expect(list.sessions[0].entries.map(\.id) == [sessionBTab.id])
        #expect(list.sessions[1].entries.map(\.id) == [sessionATab.id])

        #expect(PCodeBrowserTabList.key(for: looseNew) == nil)
        #expect(PCodeBrowserTabList.key(for: folderA) == "folder:Alpha")
        #expect(PCodeBrowserTabList.key(for: sessionATab) == "session:\(sessionA.uuidString)")
        #expect(list.groupKeys == [
            "folder:Alpha", "folder:Beta",
            "session:\(sessionB.uuidString)", "session:\(sessionA.uuidString)",
        ])

        #expect(list.visibleIDs(collapsed: []) == [
            looseNew.id, looseOld.id, folderA.id, folderB.id, sessionBTab.id, sessionATab.id,
        ])
        #expect(list.visibleIDs(collapsed: ["folder:Alpha", "session:\(sessionB.uuidString)"]) == [
            looseNew.id, looseOld.id, folderB.id, sessionATab.id,
        ])
    }
}
