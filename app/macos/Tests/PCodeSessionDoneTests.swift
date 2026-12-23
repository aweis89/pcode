import AppKit
import Foundation
import Testing
@testable import Pcode

/// The To Do view: what counts as done, and how its sections are laid out.
struct PCodeSessionDoneTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    private func isDone(
        _ mark: PCodeDoneMark? = nil, turns: Int = 3, activity: PCodeSessionPane.Activity = .idle,
        commands: Int = 0, unread: Bool = false, pinned: Bool = false, needsAction: Bool = false,
        used days: Double = 1
    ) -> Bool {
        PCodeSessionDone.isDone(
            mark: mark, turns: turns, activity: activity, runningCommands: commands, isUnread: unread,
            isPinned: pinned, needsAction: needsAction, lastActivity: ago(days: days), now: now, quietDays: 3)
    }

    @Test func markHoldsUntilTheNextTurn() {
        let mark = PCodeDoneMark(done: true, at: ago(days: 0.5), turns: 3)
        #expect(!isDone())
        #expect(isDone(mark))
        #expect(isDone(mark, pinned: true))
        // A blocker that was there when it was marked is dealt with; a new one isn't.
        #expect(!isDone(mark, needsAction: true))
        var seen = mark
        seen.needsAction = true
        #expect(isDone(seen, needsAction: true))
        #expect(!isDone(mark, turns: 4))
        #expect(!isDone(mark, activity: .running))
        #expect(!isDone(mark, activity: .waiting))
        #expect(!isDone(mark, activity: .failed))
        #expect(!isDone(mark, unread: true))
    }

    @Test func quietSessionsAreDoneUnlessStillInUse() {
        #expect(!isDone(used: 2.9))
        #expect(isDone(used: 3.1))
        #expect(!isDone(unread: true, used: 30))
        #expect(!isDone(pinned: true, used: 30))
        #expect(!isDone(needsAction: true, used: 30))
        #expect(!isDone(commands: 1, used: 30))
        // Reopening starts the quiet period again.
        #expect(!isDone(PCodeDoneMark(done: false, at: ago(days: 1), turns: 3), used: 30))
        #expect(isDone(PCodeDoneMark(done: false, at: ago(days: 4), turns: 3), used: 30))
    }

    @Test func aDeliveryMarksDoneOnceAndNeverOverridesTheUser() throws {
        let first = try #require(PCodeSessionDone.delivered("a", at: ago(days: 1), turns: 3, current: nil))
        #expect(isDone(first))
        #expect(!isDone(first, pinned: true))
        #expect(!isDone(first, commands: 1))
        #expect(PCodeSessionDone.delivered("a", at: now, turns: 5, current: first) == nil)
        #expect(PCodeSessionDone.delivered("b", at: now, turns: 5, current: first)?.delivery == "b")

        let reopened = PCodeDoneMark(done: false, at: ago(days: 0.5), turns: 3, delivery: "a")
        #expect(PCodeSessionDone.delivered("a", at: now, turns: 3, current: reopened) == nil)
        #expect(PCodeSessionDone.delivered("b", at: ago(days: 1), turns: 3, current: reopened) == nil)
        #expect(PCodeSessionDone.delivered("b", at: now, turns: 4, current: reopened)?.done == true)

        let byHand = PCodeDoneMark(done: true, at: ago(days: 1), turns: 3)
        #expect(PCodeSessionDone.delivered("a", at: now, turns: 3, current: byHand) == nil)
    }

    @Test func theViewStartsWithReadSessionsDone() throws {
        func info(_ id: String, days: Double, turns: Int = 3) throws -> PCodeSessionInfo {
            let stamp = ISO8601DateFormatter().string(from: ago(days: days))
            return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(
                #"{"id":"\#(id)","workspace":"/tmp/start","updated":"\#(stamp)","turns":\#(turns)}"#.utf8))
        }
        let reopened = PCodeDoneMark(done: false, at: ago(days: 0.1), turns: 3)
        let marks = PCodeSessionDone.starting(
            ["reopened": reopened, "outdated": reopened],
            read: [
                try info("read", days: 1), try info("reopened", days: 1),
                try info("outdated", days: 1, turns: 4), try info("old", days: 60),
            ], now: now)
        #expect(marks.keys.sorted() == ["outdated", "read", "reopened"])
        #expect(isDone(marks["read"]))
        // Not checked yet: whatever it needs may be old. Once settled, a new blocker counts.
        #expect(isDone(marks["read"], needsAction: true))
        let known = PCodeSessionDone.starting([:], read: [try info("read", days: 1)], needsAction: ["read": false], now: now)
        #expect(!isDone(known["read"], needsAction: true))
        // The next turn brings it back like any other.
        #expect(!isDone(marks["read"], turns: 4))
        #expect(marks["reopened"] == reopened)
        #expect(isDone(marks["outdated"], turns: 4))
    }

    @Test func savedQuietDaysFallBackToTheDefault() {
        #expect(PCodeSessionDone.quietDays(0) == PCodeSessionDone.defaultQuietDays)
        #expect(PCodeSessionDone.quietDays(7) == 7)
        #expect(PCodeWorkspace.openIdleExpiry == TimeInterval(PCodeSessionDone.defaultQuietDays) * 86_400)
    }

    private func candidate(
        _ id: String, draft: Bool = false, pinned: Bool = false, activity: PCodeSessionPane.Activity = .idle,
        unread: Bool = false, days: Double, done: Double? = nil
    ) -> PCodeSidebarGrouping.Candidate<String> {
        var candidate = PCodeSidebarGrouping.Candidate(
            id: id, key: "s:\(id)", isDraft: draft, isStarred: pinned, activity: activity, isUnread: unread,
            waitingSince: nil, finishedAt: ago(days: days), runningSince: nil, recencyDate: ago(days: days))
        candidate.doneDate = done.map(ago(days:))
        return candidate
    }

    @Test func sectionsPutAttentionFirstAndDoneLast() {
        let sections = PCodeSidebarGrouping.todoSections([
            candidate("done-old", days: 9, done: 9),
            candidate("done-new", pinned: true, days: 8, done: 1),
            candidate("old", days: 2),
            candidate("unread", unread: true, days: 1),
            candidate("running", activity: .running, days: 1),
            candidate("draft", draft: true, days: 3),
            candidate("new", days: 0.1),
            candidate("waiting", activity: .waiting, days: 3),
            candidate("pin", pinned: true, days: 5),
        ])
        #expect(sections.map(\.kind) == [.pinned, .todo, .running, .done])
        #expect(sections.map(\.ids) == [
            ["pin"], ["waiting", "draft", "new", "unread", "old"], ["running"], ["done-new", "done-old"],
        ])
    }

    @Test func readingAReplyDoesNotMoveItsRow() {
        let sticky = PCodeSidebarStickyRow(key: "s:b", reason: .unread, arrivedAt: ago(days: 2))
        func ids(unread: Bool, _ sticky: PCodeSidebarStickyRow?) -> [String]? {
            PCodeSidebarGrouping.todoSections(
                [candidate("a", days: 1), candidate("b", unread: unread, days: 2)], sticky: sticky).first?.ids
        }
        #expect(ids(unread: true, nil) == ["a", "b"])
        #expect(ids(unread: true, sticky) == ["a", "b"])
        #expect(ids(unread: false, sticky) == ["a", "b"])
    }

    @Test func toDoIsListedEvenWhenEmpty() {
        let none: [PCodeSidebarGrouping.Candidate<String>] = []
        #expect(PCodeSidebarGrouping.todoSections(none).map(\.kind) == [.todo])
    }

    @Test @MainActor func markingDoneMovesASessionAndReopeningBringsItBack() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = PCodeWorkspace(ghostty: ghostty)
        let history = workspace.resources.sessionHistory
        let groupKey = "PCodeWorkspaceSidebarLayoutMode"
        let saved = UserDefaults.standard.string(forKey: groupKey)
        let id = "done-\(UUID().uuidString.lowercased())"
        defer {
            history.forgetDone([id])
            UserDefaults.standard.set(saved, forKey: groupKey)
            workspace.browserRegistry.stop()
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let json = """
        {"id":"\(id)","workspace":"/tmp/\(id)","updated":"\(stamp)","title":"One","turns":1,"status":"complete"}
        """
        let info = try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
        workspace.presentedSpaceID = workspace.browserRegistry.activeSpaceID
        workspace.updateProjectScope(.explicit([info.normalizedProjectPath]), in: workspace.activeSpaceID)
        history.allHistory = [info]
        history.publish()
        let row = PCodeSidebarRow.recent(info)

        // Other views never offer it.
        workspace.sidebarList.groupMode = .status
        #expect(workspace.sidebarList.doneAction(for: row) == nil)

        workspace.sidebarList.groupMode = .todo
        func section() -> PCodeSidebarFlatSectionKind? {
            workspace.sidebarList.flatSections().first { $0.entries.contains { $0.row.sessionID == id } }?.kind
        }
        #expect(section() == .todo)
        #expect(workspace.sidebarList.doneAction(for: row) == .markDone)
        workspace.setDone(true, row: row)
        #expect(section() == .done)
        #expect(workspace.sidebarList.doneAction(for: row) == .reopen)
        workspace.setDone(false, row: row)
        #expect(section() == .todo)
    }

    @Test @MainActor func theFirstCheckSettlesWhatAStartingMarkNeeds() throws {
        let id = "settle-\(UUID().uuidString.lowercased())"
        let stamp = ISO8601DateFormatter().string(from: Date())
        let info = try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(
            #"{"id":"\#(id)","workspace":"/tmp/settle","updated":"\#(stamp)","turns":1}"#.utf8))
        let key = "PCodeWorkspaceToDoStarted", started = UserDefaults.standard.object(forKey: key)
        let store = PCodeHistoryStore()
        defer {
            store.forgetDone([id])
            UserDefaults.standard.set(started, forKey: key)
        }
        store.startToDo(read: [info], needsAction: [:], open: [])
        #expect(store.doneMarks[id]?.done == true && store.doneMarks[id]?.needsAction == nil)
        func check(_ status: PCodeWorkSnapshot.Status) {
            store.reviewed([PCodeReviewItem(
                project: "/tmp/settle", title: "", snapshot: .init(sessionID: id, status: status, reason: ""),
                checkedAt: Date())])
        }
        check(.waiting)
        #expect(store.doneMarks[id]?.needsAction == false)
        check(.blocked)
        #expect(store.doneMarks[id]?.needsAction == false)
    }

    /// To Do lists all recent work; the slice the other views and the Board read must not grow.
    @Test @MainActor func recentWorkStaysOutOfTheSharedHistory() throws {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let all = try (0..<30).map { index in
            try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(
                #"{"id":"todo-slice-\#(index)","workspace":"/tmp/todo-slice","updated":"\#(stamp)","turns":1}"#.utf8))
        }
        let store = PCodeHistoryStore()
        var inputs = PCodeHistoryStore.Inputs()
        store.inputs = { inputs }
        store.allHistory = all
        store.publish()
        #expect(store.history.count == PCodeHistoryStore.initialRecentLimit)
        #expect(store.todoHistory.isEmpty)
        inputs.todoPages = [(limit: 12, scope: .all)]
        store.publish()
        #expect(store.history.count == PCodeHistoryStore.initialRecentLimit)
        #expect(store.todoHistory.count == all.count)
    }
}
