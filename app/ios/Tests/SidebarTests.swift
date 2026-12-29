import Foundation
import Testing

@testable import PcodeMobile

struct SidebarTests {
    private func session(
        _ id: String, project: String = "pcode", path: String? = nil, host: String? = nil
    ) -> Session {
        var session = Session(
            id: id, title: id, project: project, model: "", state: "idle", unseen: false, updated: 100, host: host)
        session.projectPath = path
        return session
    }

    @Test func aFoldedGroupKeepsOnlyTheOpenSession() {
        let pinned = SessionSection(group: .pinned, sessions: [session("a"), session("b", host: "new-1")])
        func rows(_ open: String?, folded: Bool = true) -> [String] {
            Sidebar.rows(in: pinned, folded: folded, open: open, lastRead: "a").map(\.id)
        }
        #expect(rows(nil) == [])
        #expect(rows("elsewhere") == [])
        #expect(rows("b") == ["b"])
        #expect(rows("new-1") == ["b"]) // Opened by its host's name.
        #expect(rows(nil, folded: false) == ["a", "b"])
    }

    @Test func foldedReadShowsTheOpenSessionElseTheLastRead() {
        let read = SessionSection(group: .read, sessions: [session("a"), session("b"), session("c")])
        func rows(open: String?, last: String?) -> [String] {
            Sidebar.rows(in: read, folded: true, open: open, lastRead: last).map(\.id)
        }
        #expect(rows(open: "c", last: "b") == ["c"])
        #expect(rows(open: "elsewhere", last: "b") == ["b"])
        #expect(rows(open: nil, last: "gone") == ["a"])
        #expect(rows(open: nil, last: nil) == ["a"])
    }

    @Test func steppingGoesOnFromWhereAReadSessionWas() {
        let before = ["a", "b", "c", "r"]
        let after = ["a", "c", "b", "r"] // b was read, and moved to Read.
        let order = Sidebar.order(after, placing: "b", asIn: before)
        #expect(order == before)
        #expect(Sidebar.neighbour(in: order, of: "b", forward: true) == "c")
        #expect(Sidebar.neighbour(in: order, of: "b", forward: false) == "a")
        // What followed it may be gone too.
        #expect(Sidebar.order(["a", "r", "b"], placing: "b", asIn: before) == ["a", "b", "r"])
        #expect(Sidebar.order(after, placing: "b", asIn: []) == after)
        #expect(Sidebar.order(after, placing: nil, asIn: before) == after)
    }

    @Test func unreadSteppingSkipsTheRestAndWraps() {
        let order = ["a", "b", "c", "d"]
        let unread: Set = ["b", "d"]
        func next(_ current: String?, _ forward: Bool = true) -> String? {
            Sidebar.neighbour(in: order, of: current, forward: forward, where: unread.contains)
        }
        #expect(next(nil) == "b")
        #expect(next(nil, false) == "d")
        #expect(next("b") == "d")
        #expect(next("d") == "b")
        #expect(next("a", false) == "d")
        #expect(Sidebar.neighbour(in: order, of: "b", forward: true) { $0 == "b" } == nil)
        #expect(Sidebar.neighbour(in: ["a"], of: "a", forward: true) == nil)
        #expect(Sidebar.neighbour(in: [], of: nil, forward: true) == nil)
    }

    @Test func projectsAreToldApartByFolder() {
        let projects = SidebarProject.all(in: [
            session("1", project: "web", path: "/work/web"),
            session("2", project: "web", path: "/home/web"),
            session("3", project: "web", path: "/work/web"),
            session("4", project: "api", path: "/work/api"),
            session("5", project: "old"), // From a pcode that doesn't send folders.
        ])
        #expect(projects.map(\.name) == ["api", "old", "web (home)", "web (work)"])
        #expect(projects.last == SidebarProject(session("9", project: "web", path: "/work/web")))
        #expect(projects[1].id == "old")
    }

    @Test func foldingIsRememberedAndNeedsYouNeverFolds() {
        #expect(Sidebar.folded("read") == [.read])
        #expect(Sidebar.folded("needs,unread,later") == [.unread])
        let both = Sidebar.toggling(.pinned, in: "read")
        #expect(both == "pinned,read")
        #expect(Sidebar.toggling(.read, in: both) == "pinned")
        #expect(Sidebar.toggling(.pinned, in: "pinned") == "")
    }
}
