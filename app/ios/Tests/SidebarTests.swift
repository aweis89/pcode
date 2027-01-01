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

    @Test func compactAgeUsesWholeUnitsAndToleratesClockSkew() {
        let now = Date.now
        func age(_ seconds: Double) -> String { Sidebar.age(since: now.addingTimeInterval(-seconds), now: now) }
        #expect(age(-30) == "now")
        #expect(age(59) == "now")
        #expect(age(60) == "1m")
        #expect(age(3599) == "59m")
        #expect(age(3600) == "1h")
        #expect(age(86400) == "1d")
        #expect(age(1209600) == "2w")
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
        // A pin that needs the user is never folded away.
        #expect(Sidebar.rows(in: pinned, folded: true, open: "b", lastRead: nil, needsUser: { $0.id == "a" })
            .map(\.id) == ["a", "b"])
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

    @Test @MainActor func toDoKeepsWhatWasReadUntilItIsDone() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = Gateway(machines: Machines(defaults: defaults), defaults: defaults)
        func make(_ id: String, group: String, state: String = "idle", pinned: Bool = false, done: Bool?) -> Session {
            Session(
                id: id, title: id, project: "p", model: "", state: state, unseen: group == "unread",
                updated: 1, host: nil, group: group, mark: "1:complete", pinned: pinned, done: done)
        }
        let all = [
            make("read", group: "read", done: false), make("unread", group: "unread", done: false),
            make("done", group: "read", done: true), make("pinned", group: "read", pinned: true, done: false),
            make("pinned done", group: "read", pinned: true, done: true),
            make("failed", group: "needs", state: "failed", done: false),
            make("working", group: "running", state: "working", done: nil),
        ]
        func sections() -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: SessionSection.sections(
                from: all, group: gateway.group(of:), doneAt: gateway.doneAt)
                .map { ($0.group.rawValue, $0.sessions.map(\.id)) })
        }
        // An older Mac has only Status, and nothing to mark.
        gateway.receive(.hello(version: Gateway.version, readSync: true))
        #expect(sections()["read"] == ["read", "done"] && gateway.doneTarget(all[0]) == nil)

        gateway.receive(.hello(version: Gateway.version, readSync: true, doneSync: true))
        #expect(sections() == [
            "pinned": ["pinned"], "needs": ["failed"], "todo": ["read", "unread"],
            "running": ["working"], "done": ["done", "pinned done"],
        ])
        #expect(gateway.isUnread(all[1]))
        #expect(gateway.doneTarget(all[0]) == true && gateway.doneTarget(all[2]) == false)
        #expect(gateway.doneTarget(all[6]) == nil)
        // Shown at once, before the Mac answers.
        gateway.setDone(true, for: [all[1], all[5]])
        #expect(sections()["done"] == ["unread", "failed", "done", "pinned done"])

        gateway.sidebarView = .status
        #expect(sections()["unread"] == ["unread"] && gateway.doneTarget(all[0]) == nil)
        #expect(Gateway(machines: Machines(defaults: defaults), defaults: defaults).sidebarView == .status)
    }

    @Test func theLastSessionDoneIsListedFirst() throws {
        func make(_ id: String, updated: Int, doneAt: Int?) throws -> Session {
            let at = doneAt.map { #","done_at":\#($0)"# } ?? ""
            let json = #"{"id":"\#(id)","title":"","project":"p","model":"","state":"idle","unseen":false,"#
                + #""updated":\#(updated),"done":true\#(at)}"#
            return try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        }
        let all = [
            try make("used last", updated: 9, doneAt: 10), try make("older Mac", updated: 8, doneAt: nil),
            try make("done last", updated: 1, doneAt: 20),
        ]
        func order(_ group: SessionGroup) -> [String]? {
            SessionSection.sections(from: all, group: { _ in group }).first?.sessions.map(\.id)
        }
        #expect(order(.done) == ["done last", "used last", "older Mac"])
        #expect(order(.read) == all.map(\.id))
    }

    @Test @MainActor func aSessionSaysWhyItMayNeedTheUser() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = Gateway(machines: Machines(defaults: defaults), defaults: defaults)
        gateway.receive(.hello(version: Gateway.version, readSync: true, doneSync: true))
        func make(_ id: String, group: String = "read", held: String? = nil) -> Session {
            Session(
                id: id, title: id, project: "p", model: "", state: "idle", unseen: group == "unread",
                updated: 1, host: nil, group: group, mark: "1:complete", done: false, held: held)
        }
        #expect(gateway.hold(make("plain")) == nil)
        #expect(gateway.hold(make("open", held: "Not merged into main")) == "Not merged into main")
        #expect(gateway.hold(make("unread", group: "unread"))?.contains("read the reply") == true)
        gateway.drafts["draft"] = "Later"
        #expect(gateway.hold(make("draft")) == "Has an unsent message")
        // Done by going quiet, a session with a message waiting here stays. One marked by hand goes.
        var draft = make("draft")
        (draft.done, draft.quiet) = (true, true)
        #expect(gateway.group(of: draft) == .todo)
        draft.quiet = nil
        #expect(gateway.group(of: draft) == .done)
    }

    @Test func foldingIsRememberedAndNeedsYouNeverFolds() {
        #expect(Sidebar.folded(Sidebar.foldedAtFirst) == [.done, .read])
        #expect(Sidebar.folded("read") == [.read])
        #expect(Sidebar.folded("needs,unread,later") == [.unread])
        let both = Sidebar.toggling(.pinned, in: "read")
        #expect(both == "pinned,read")
        #expect(Sidebar.toggling(.read, in: both) == "pinned")
        #expect(Sidebar.toggling(.pinned, in: "pinned") == "")
    }
}
