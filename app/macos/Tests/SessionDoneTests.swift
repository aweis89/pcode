import AppKit
import Foundation
import Testing
@testable import Pcode

/// The To Do view: what counts as done, and how its sections are laid out.
struct SessionDoneTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    private func isDone(
        _ mark: DoneMark? = nil, turns: Int = 3, activity: SessionPane.Activity = .idle,
        commands: Int = 0, pinned: Bool = false, needsAction: Bool = false,
        used days: Double = 1
    ) -> Bool {
        SessionDone.isDone(
            mark: mark, turns: turns, activity: activity, runningCommands: commands,
            isPinned: pinned, needsAction: needsAction, lastActivity: ago(days: days), now: now, quietDays: 3)
    }

    @Test func markHoldsUntilTheNextTurn() {
        let mark = DoneMark(done: true, at: ago(days: 0.5), turns: 3)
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
    }

    @Test func quietSessionsAreDoneUnlessStillInUse() {
        #expect(!isDone(used: 2.9))
        #expect(isDone(used: 3.1))
        #expect(!isDone(pinned: true, used: 30))
        #expect(!isDone(needsAction: true, used: 30))
        #expect(!isDone(commands: 1, used: 30))
        // Reopening starts the quiet period again.
        #expect(!isDone(DoneMark(done: false, at: ago(days: 1), turns: 3), used: 30))
        #expect(isDone(DoneMark(done: false, at: ago(days: 4), turns: 3), used: 30))
    }

    @Test func aDeliveryMarksDoneOnceAndNeverOverridesTheUser() throws {
        let first = try #require(SessionDone.delivered("a", at: ago(days: 1), turns: 3, current: nil))
        #expect(isDone(first))
        #expect(!isDone(first, pinned: true))
        #expect(!isDone(first, commands: 1))
        #expect(SessionDone.delivered("a", at: now, turns: 5, current: first) == nil)
        #expect(SessionDone.delivered("b", at: now, turns: 5, current: first)?.delivery == "b")

        let reopened = DoneMark(done: false, at: ago(days: 0.5), turns: 3, delivery: "a")
        #expect(SessionDone.delivered("a", at: now, turns: 3, current: reopened) == nil)
        #expect(SessionDone.delivered("b", at: ago(days: 1), turns: 3, current: reopened) == nil)
        #expect(SessionDone.delivered("b", at: now, turns: 4, current: reopened)?.done == true)

        let byHand = DoneMark(done: true, at: ago(days: 1), turns: 3)
        #expect(SessionDone.delivered("a", at: now, turns: 3, current: byHand) == nil)
    }

    private func info(_ id: String, days: Double, turns: Int = 3, before date: Date) throws -> SessionInfo {
        let stamp = ISO8601DateFormatter().string(from: date.addingTimeInterval(-days * 86_400))
        return try JSONDecoder().decode(SessionInfo.self, from: Data(
            #"{"id":"\#(id)","workspace":"/tmp/start","updated":"\#(stamp)","turns":\#(turns)}"#.utf8))
    }

    @Test func withNoQuietPeriodOnlyAMarkIsDone() {
        func isDone(_ mark: DoneMark?) -> Bool {
            SessionDone.isDone(mark: mark, turns: 3, activity: .idle, lastActivity: ago(days: 900), now: now, quietDays: 0)
        }
        #expect(!isDone(nil))
        #expect(!isDone(DoneMark(done: false, at: ago(days: 800), turns: 3)))
        #expect(isDone(DoneMark(done: true, at: ago(days: 800), turns: 3)))
        #expect(SessionDone.title(quietDays: 0) == "Never")
    }

    @Test func turningTheQuietRuleOffKeepsWhatItPutAway() throws {
        let marked = DoneMark(done: true, at: ago(days: 20), turns: 3)
        let marks = SessionDone.keepingQuiet(
            ["marked": marked, "outdated": marked, "reopened": DoneMark(done: false, at: ago(days: 1), turns: 3)],
            sessions: [
                try info("quiet", days: 5, before: now), try info("recent", days: 2, before: now),
                try info("marked", days: 30, before: now), try info("reopened", days: 30, before: now),
                try info("outdated", days: 10, turns: 4, before: now),
            ], quietDays: 3, now: now)
        #expect(marks["marked"] == marked)
        #expect(marks["recent"] == nil && marks["reopened"]?.done == false)
        for (id, turns) in ["quiet": 3, "outdated": 4] {
            #expect(isDone(marks[id], turns: turns))
            // As under the rule, what is in use stays, and a new turn brings it back.
            #expect(!isDone(marks[id], turns: turns, pinned: true))
            #expect(!isDone(marks[id], turns: turns, needsAction: true))
            #expect(!isDone(marks[id], turns: turns + 1))
        }
    }

    @Test @MainActor func theQuietRuleIsSettledOnceEachTimeItGoesOff() throws {
        let scratch = ScratchDefaults("done-quiet")
        defer { scratch.remove() }
        let store = HistoryStore(defaults: scratch.defaults)
        #expect(store.doneAfterDays == 0)
        let saved = [try info("old", days: 5, before: Date()), try info("new", days: 2, before: Date())]
        store.allHistory = saved
        store.keepQuietDone()
        #expect(store.doneMarks.isEmpty) // Not loaded yet.
        store.accept(.init(
            listed: saved, archived: [], hosted: [], lockedRunning: [], stoppedEntries: [:], attention: [:], gone: []))
        store.keepQuietDone()
        #expect(Set(store.doneMarks.keys) == ["old"])
        store.setDone(false, sessionID: "old")
        store.keepQuietDone()
        #expect(store.doneMarks["old"]?.done == false)
        // On at one day and off again, "new" had gone.
        store.doneAfterDays = 1
        #expect(store.doneMarks["new"] == nil)
        store.doneAfterDays = 0
        #expect(store.doneMarks["new"]?.done == true && store.doneMarks["old"]?.done == false)
        #expect(HistoryStore(defaults: scratch.defaults).doneMarks == store.doneMarks)
    }

    @Test func aFailureOnDiskSaysWhen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("failed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func failed(_ status: String) throws -> Date? {
            let folder = root.appendingPathComponent("s1")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"turns":2,"status":"\#(status)","updated":"2026-12-24T00:00:00.123456+00:00"}"#.utf8)
                .write(to: folder.appendingPathComponent("session.json"))
            return try #require(SessionInfo.diskReadState(sessionID: "s1", root: root)).failed
        }
        #expect(try failed("complete") == nil)
        let date = try #require(try failed("failed"))
        #expect(abs(date.timeIntervalSince1970 - 1_798_070_400.123) < 0.01)
    }

    @Test @MainActor func doneIsSharedWithPhones() throws {
        let scratch = ScratchDefaults("done-share")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("done-\(UUID().uuidString)")
        defer {
            scratch.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let appURL = folder.appendingPathComponent("app-done.json")
        func shared() -> DoneShare.Shared? {
            (try? Data(contentsOf: appURL)).flatMap { try? JSONDecoder().decode(DoneShare.Shared.self, from: $0) }
        }
        let store = HistoryStore(
            defaults: scratch.defaults, sharedPinned: folder.appendingPathComponent("app-pinned.json"))
        let share = try #require(store.doneShare)
        store.setDone(["a": true])
        #expect(shared() == nil)
        store.startSharingDone()
        #expect(shared()?.afterDays == 0 && shared()?.sessions["a"]?.done == true)

        let phones = #"{"sessions":{"b":{"done":true,"updated":201,"turns":2},"a":{"done":false,"updated":200,"turns":1},"#
            + #""bad":{"done":"yes","updated":202}}}"#
        try Data(phones.utf8).write(to: folder.appendingPathComponent("mobile-done.json"))
        let pending = share.pending()
        #expect(pending.map(\.session) == ["a", "b"] && pending.map(\.done) == [false, true])
        share.markApplied(pending)
        store.setDone(["a": false, "b": true], dates: ["b": Date(timeIntervalSince1970: 201)])
        #expect(shared()?.sessions["b"]?.at == 201)
        #expect(shared()?.mobileApplied == 201 && shared()?.sessions["a"]?.done == false)
        #expect(share.pending().isEmpty)
        share.setWork(needingAction: ["b"], open: ["b": "Checks failed"], merged: ["c"], marks: store.doneMarks, afterDays: 0)
        #expect(shared()?.openWork == ["b": "Checks failed"] && shared()?.mergedWork == ["c"])
        #expect(shared()?.needingAction == ["b"] && shared()?.sessions["b"]?.needsAction == false)
        // Remembered over a restart.
        #expect(DoneShare(folder: folder, defaults: scratch.defaults).applied == 201)
    }

    private func candidate(
        _ id: String, draft: Bool = false, pinned: Bool = false, activity: SessionPane.Activity = .idle,
        unread: Bool = false, days: Double, done: Double? = nil
    ) -> SidebarGrouping.Candidate<String> {
        var candidate = SidebarGrouping.Candidate(
            id: id, key: "s:\(id)", isDraft: draft, isStarred: pinned, activity: activity, isUnread: unread,
            waitingSince: nil, finishedAt: ago(days: days), runningSince: nil, recencyDate: ago(days: days))
        candidate.doneDate = done.map(ago(days:))
        return candidate
    }

    @Test func sectionsPutAttentionFirstAndDoneLast() {
        let sections = SidebarGrouping.todoSections([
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

    @Test func pinsAreSortedByStatus() {
        let sections = SidebarGrouping.todoSections([
            candidate("idle", pinned: true, days: 0.1),
            candidate("running", pinned: true, activity: .running, days: 1),
            candidate("unread", pinned: true, unread: true, days: 2),
            candidate("waiting", pinned: true, activity: .waiting, days: 3),
        ])
        #expect(sections.map(\.kind) == [.pinned, .todo])
        #expect(sections.first?.ids == ["waiting", "unread", "running", "idle"])
    }

    @Test func readingAReplyDoesNotMoveItsRow() {
        for unread in [true, false] {
            let sections = SidebarGrouping.todoSections(
                [candidate("a", days: 1), candidate("b", unread: unread, days: 2)])
            #expect(sections.first?.ids == ["a", "b"])
        }
    }

    @Test func toDoIsListedEvenWhenEmpty() {
        let none: [SidebarGrouping.Candidate<String>] = []
        #expect(SidebarGrouping.todoSections(none).map(\.kind) == [.todo])
    }

    @Test @MainActor func markingDoneMovesASessionAndReopeningBringsItBack() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let history = workspace.resources.sessionHistory
        let groupKey = "PCodeWorkspaceSidebarLayoutMode"
        let saved = UserDefaults.standard.string(forKey: groupKey)
        let id = "done-\(UUID().uuidString.lowercased())"
        defer {
            history.forgetDone([id])
            UserDefaults.standard.set(saved, forKey: groupKey)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let json = """
        {"id":"\(id)","workspace":"/tmp/\(id)","updated":"\(stamp)","title":"One","turns":1,"status":"complete"}
        """
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.updateProjectScope(.explicit([info.normalizedProjectPath]), in: workspace.activeSpaceID)
        history.allHistory = [info]
        history.publish()
        let row = SidebarRow.recent(info)

        // Other views never offer it.
        workspace.sidebarList.groupMode = .status
        #expect(workspace.sidebarList.doneAction(for: row) == nil)
        // Status puts sessions away by reading, with the same button on unread rows only.
        workspace.setUnread(false, row: row)
        #expect(workspace.sidebarList.rowButton(for: row) == nil)
        workspace.setUnread(true, row: row)
        #expect(workspace.sidebarList.rowButton(for: row) == .markRead)
        workspace.setUnread(false, row: row)
        #expect(workspace.sidebarList.rowButton(for: row) == nil)

        workspace.sidebarList.groupMode = .todo
        func section() -> SidebarFlatSectionKind? {
            workspace.sidebarList.flatSections().first { $0.entries.contains { $0.row.sessionID == id } }?.kind
        }
        #expect(section() == .todo)
        #expect(workspace.sidebarList.doneAction(for: row) == .markDone)
        workspace.setDone(true, row: row)
        #expect(section() == .done)
        #expect(workspace.sidebarList.doneAction(for: row) == .reopen)
        workspace.setDone(false, row: row)
        #expect(section() == .todo)

        // A question left after the turn ended can be marked done, which answers it.
        let attention = workspace.resources.attention
        let flag = SessionAttention(id: "flag-\(id)", sessionID: id, kind: "incomplete", message: "Unfinished")
        attention.receive(flag)
        #expect(workspace.statusResolution(for: row).activity == .waiting)
        #expect(workspace.sidebarList.doneAction(for: row) == .markDone)
        workspace.setDone(true, row: row)
        #expect(attention.event(for: id) == nil)
        #expect(section() == .done)

        // So does its work's warning, until it is reopened.
        workspace.setDone(false, row: row)
        workspace.reviewItems[id] = ReviewItem(
            project: info.normalizedProjectPath, title: "One",
            snapshot: WorkSnapshot(sessionID: id, status: .blocked, reason: "Uncommitted changes"), checkedAt: Date())
        #expect(workspace.rowFacts.workNeedsAction(id))
        workspace.setDone(true, row: row)
        #expect(!workspace.rowFacts.workNeedsAction(id))
        workspace.setDone(false, row: row)
        #expect(workspace.rowFacts.workNeedsAction(id))
        workspace.reviewItems[id] = nil

        // Or dismissed on its own, which leaves the session where it was.
        workspace.setDone(false, row: row)
        attention.receive(flag)
        workspace.dismissAttention(row: row)
        #expect(attention.event(for: id) == nil)
        #expect(workspace.statusResolution(for: row).activity == .idle)
        #expect(section() == .todo)
    }

    @Test func aWorkWarningGoesUntilTheProblemChanges() throws {
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(
            #"{"id":"warned","workspace":"/tmp/warned","updated":"2026-12-24T00:00:00Z","turns":3}"#.utf8))
        let work = WorkSnapshot(sessionID: "warned", status: .blocked, reason: "Uncommitted changes")
        var facts = SidebarRowFacts(
            historyByID: ["warned": info],
            reviewItems: ["warned": ReviewItem(project: "/tmp/warned", title: "", snapshot: work, checkedAt: now)])
        let row = SidebarRow.recent(info)
        #expect(facts.workNeedsAction("warned") && facts.workStatus(for: row) == .blocked)

        facts.dismissedWarnings = ["warned": work.warningToken]
        #expect(!facts.workNeedsAction("warned") && facts.workStatus(for: row) == nil)
        // A different problem warns again.
        facts.dismissedWarnings = ["warned": "blocked:Checks failed"]
        #expect(facts.workNeedsAction("warned"))

        // To Do starts with marks the user never made, which dismiss nothing.
        facts.dismissedWarnings = [:]
        facts.doneMarks = ["warned": DoneMark(done: true, at: now, turns: 3, needsAction: true)]
        #expect(facts.workNeedsAction("warned"))
    }

    @Test func onlyAFlagLeavesARowMarkable() {
        let flag = SessionAttention(id: "f", sessionID: "s", kind: "question", message: "?")
        #expect(SidebarStatus.resolve(attention: flag).waitsOnFlagOnly)
        #expect(!SidebarStatus.resolve(paneActivity: .waiting, attention: flag).waitsOnFlagOnly)
    }

    /// Marks from when To Do started with everything read as done say nothing of what it needed.
    @Test @MainActor func theFirstCheckSettlesWhatAnOldMarkNeeds() throws {
        let scratch = ScratchDefaults("done-settle")
        defer { scratch.remove() }
        let old = ["old": DoneMark(done: true, at: now, turns: 1, needsAction: nil)]
        scratch.defaults.set(try JSONEncoder().encode(old), forKey: "PCodeWorkspaceDoneMarks")
        let store = HistoryStore(defaults: scratch.defaults)
        func check(_ status: WorkSnapshot.Status) {
            store.reviewed([ReviewItem(
                project: "/tmp/settle", title: "", snapshot: .init(sessionID: "old", status: status, reason: ""),
                checkedAt: Date())])
        }
        check(.waiting)
        #expect(store.doneMarks["old"]?.needsAction == false)
        check(.blocked)
        #expect(store.doneMarks["old"]?.needsAction == false)
    }

    @Test @MainActor func deliveryMarksDoneOnlyWhenTurnedOn() throws {
        let id = "delivered-\(UUID().uuidString.lowercased())"
        let key = HistoryStore.doneWhenDeliveredKey, saved = UserDefaults.standard.object(forKey: key)
        let store = HistoryStore()
        defer {
            store.forgetDone([id])
            UserDefaults.standard.set(saved, forKey: key)
        }
        store.allHistory = [try SessionSearchTests.info(id, name: "Merged", workspace: "/tmp/delivered")]
        store.publish()
        func deliver(_ number: Int) {
            store.reviewed([ReviewItem(
                project: "/tmp/delivered", title: "",
                snapshot: .init(sessionID: id, status: .done, reason: "", source: .pullRequest, changeID: "\(number)"),
                checkedAt: Date())])
        }
        UserDefaults.standard.removeObject(forKey: key)
        deliver(1)
        #expect(store.doneMarks[id]?.done != true)
        // Turning it on leaves alone what was delivered before, and acts on what comes next.
        UserDefaults.standard.set(true, forKey: key)
        deliver(1)
        #expect(store.doneMarks[id]?.done != true)
        deliver(2)
        #expect(store.doneMarks[id]?.done == true && store.doneMarks[id]?.automatic == true)
    }

    /// To Do lists all recent work; the slice the other views and the Board read must not grow.
    @Test @MainActor func recentWorkStaysOutOfTheSharedHistory() throws {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let all = try (0..<30).map { index in
            try JSONDecoder().decode(SessionInfo.self, from: Data(
                #"{"id":"todo-slice-\#(index)","workspace":"/tmp/todo-slice","updated":"\#(stamp)","turns":1}"#.utf8))
        }
        let store = HistoryStore()
        var inputs = HistoryStore.Inputs()
        store.inputs = { inputs }
        store.allHistory = all
        store.publish()
        #expect(store.history.count == HistoryStore.initialRecentLimit)
        #expect(store.todoHistory.isEmpty)
        inputs.todoPages = [(limit: 12, scope: .all)]
        store.publish()
        #expect(store.history.count == HistoryStore.initialRecentLimit)
        #expect(store.todoHistory.count == all.count)
    }
}
