import Foundation
import Testing
@testable import Pcode

@Suite
struct ProjectSummaryTests {
    @Test func countsResolvedStatusesAcrossOpenAndSavedSessions() throws {
        func session(_ id: String) throws -> SessionInfo {
            let data = Data("""
            {"id":"\(id)","workspace":"/tmp/proj","updated":"2026-11-26T02:00:00+00:00","title":"Saved","turns":1}
            """.utf8)
            return try JSONDecoder().decode(SessionInfo.self, from: data)
        }
        let open = try session("open")
        let saved = try session("saved")
        let failed = try session("failed")
        let running = try session("running")
        let group = ProjectGroup(
            path: "/tmp/proj", openPanes: [], dormantSessions: [open],
            recentSessions: [saved, failed, running], starredSessionIDs: [saved.id],
            rowActivities: [
                SidebarRow.dormant(open).key: .waiting,
                SidebarRow.recent(saved).key: .waiting,
                SidebarRow.recent(failed).key: .failed,
                SidebarRow.recent(running).key: .running,
            ])
        let summary = group.activityCounts.description(unread: group.unreadCount([failed.id]), collapsed: true)
        #expect(summary == "Collapsed, 2 waiting for input, 1 failed or incomplete, 1 unread session, 1 running")
    }

    @Test func quietFolderAnnouncesOnlyDisclosureState() {
        let counts = ProjectGroup.ActivityCounts()
        #expect(counts.description(unread: 0, collapsed: false) == "Expanded")
        #expect(counts.description(unread: 0, collapsed: true) == "Collapsed")
    }
}
