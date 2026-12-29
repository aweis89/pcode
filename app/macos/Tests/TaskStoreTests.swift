import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// Verifies `TaskStore` against the shared `tests/data/task_cases.json` fixtures
/// so Swift and Python never drift on project keys, frontmatter parsing, or formatting,
/// plus tests CRUD and pure Kanban board column derivation.
@Suite
struct TaskStoreTests {
    @Test func unchangedSnapshotsSkipParsingAndPartialWritesRetry() {
        let cache = SnapshotCache<Int, String>()
        var loads = 0
        func read(_ version: Int, _ value: String?) -> String? {
            cache.value("file", version: version) {
                loads += 1
                return value
            }
        }
        for _ in 0..<20 { #expect(read(1, "first") == "first") }
        #expect(loads == 1)
        #expect(read(2, nil) == nil)
        #expect(read(2, "replacement") == "replacement")
        #expect(loads == 3)
    }

    @Test func jiraSnapshotSurvivesLocalEdits() throws {
        let snapshot = #"{"instance":"https://example.atlassian.net","id":"42","key":"EX-2","title":"Fix paging","description":"First\nSecond","url":"https://example.atlassian.net/browse/EX-2","status":"Open","priority":"High","updated":"today"}"#
        var task = BoardTask(id: "abc", title: "Fix paging", extra: [.init(key: "jira", value: snapshot)])
        #expect(task.bodyPreview == "First")
        task.body = "Local notes"
        let parsed = try TaskStore.parse(TaskStore.format(task))
        #expect(parsed.jira?.link?.absoluteString == "https://example.atlassian.net/browse/EX-2")
        #expect(parsed.promptText.contains("First\nSecond"))
        #expect(parsed.promptText.hasSuffix("Local notes"))
        task.extra = [.init(key: "jira", value: snapshot.replacingOccurrences(of: "https:", with: "file:"))]
        #expect(task.jira?.link == nil)
    }

    @Test func completionFollowsTheTurnNotTheUnreadBadge() throws {
        let now = Date()
        func snapshot(_ activity: SessionPane.Activity, date: Date, remaining: Int = 0) -> BoardSessionSnapshot {
            BoardSessionSnapshot(
                sessionID: "s", paneID: nil, title: "Session", activity: activity,
                failureReason: nil, isUnread: true, isOpenPane: false, isHosted: true,
                worktreeName: nil, planCompleted: 0, planTotal: remaining, planHeadline: nil, updatedDate: date
            )
        }
        let decision = BoardDecision(sessionID: "s", date: now, reason: "Merged into main")
        for linked in [false, true] {
            let tasks = linked ? [BoardTask(id: "linked01", title: "Task", done: true, sessionID: "s")] : []
            let key = linked ? "task:linked01" : "session:s"
            func column(_ session: BoardSessionSnapshot) throws -> BoardCard {
                let columns = TaskBoard.buildColumns(tasks: tasks, sessions: [session], decisions: [key: decision])
                return try #require(columns.values.flatMap { $0 }.first)
            }
            let card = try column(snapshot(.idle, date: now))
            #expect(card.column == .done)
            #expect(card.session?.isUnread == true)
            #expect(card.completionReason == decision.reason)
            #expect(try column(snapshot(.idle, date: now.addingTimeInterval(1))).column == .needsYou)
            #expect(try column(snapshot(.idle, date: now, remaining: 1)).column == .needsYou)
            #expect(try column(snapshot(.failed, date: now)).column == .needsYou)
            #expect(try column(snapshot(.waiting, date: now)).column == .needsYou)
            #expect(try column(snapshot(.running, date: now)).column == .running)
        }
    }

    @Test func sessionWaitingOnCommandsRunsUnlessItNeedsYouOrIsDone() throws {
        let now = Date()
        func card(
            commands: Int = 1, activity: SessionPane.Activity = .idle,
            attention: SessionAttention? = nil, decision: BoardDecision? = nil, linked: Bool
        ) throws -> BoardCard {
            let session = BoardSessionSnapshot(
                sessionID: "s", paneID: nil, title: "Session", activity: activity,
                failureReason: nil, isUnread: true, isOpenPane: true, isHosted: true,
                worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now,
                attention: attention, runningCommands: commands)
            let tasks = linked ? [BoardTask(id: "linked01", title: "Task", sessionID: "s")] : []
            let columns = TaskBoard.buildColumns(
                tasks: tasks, sessions: [session],
                decisions: decision.map { [linked ? "task:linked01" : "session:s": $0] } ?? [:])
            return try #require(columns.values.flatMap { $0 }.first)
        }
        for linked in [false, true] {
            let waiting = try card(linked: linked)
            #expect(waiting.column == .running)
            #expect(waiting.needsYouReason == nil)
            #expect(try card(commands: 0, linked: linked).column == .needsYou)
            #expect(try card(activity: .failed, linked: linked).column == .needsYou)
            #expect(try card(activity: .waiting, linked: linked).column == .needsYou)
            let review = WorkSnapshot(sessionID: "s", status: .review, reason: "Ready to merge")
            #expect(try card(
                decision: .init(sessionID: "s", date: now, reason: "", work: review), linked: linked
            ).column == .needsYou)
        }
        let done = BoardDecision(sessionID: "s", date: now, reason: "Merged into main")
        #expect(try card(decision: done, linked: false).column == .done)
    }

    @Test func reopenedSessionRemainsVisibleAndReactivatesBlockers() {
        let date = Date()
        let session = BoardSessionSnapshot(
            sessionID: "s", paneID: nil, title: "Session", activity: .idle,
            failureReason: nil, isUnread: false, isOpenPane: false, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: date
        )
        let reopened = BoardDecision(sessionID: "s", date: date, reason: "")
        let unlinked = TaskBoard.buildColumns(tasks: [], sessions: [session], decisions: ["session:s": reopened])
        #expect(unlinked[.needsYou]?.first?.sessionID == "s")
        let previous = BoardDecision(sessionID: "s", date: date.addingTimeInterval(-5), reason: "Committed")
        let linked = TaskBoard.buildColumns(tasks: [
            BoardTask(id: "linked01", title: "Task", done: true, sessionID: "s"),
            BoardTask(id: "next0001", title: "Next", blockedBy: ["linked01"])
        ], sessions: [session], decisions: ["task:linked01": previous])
        #expect(linked[.backlog]?.first?.isBlocked == true)
    }

    struct ProjectKeyCase: Decodable, Sendable, CustomTestStringConvertible {
        let path: String
        let key: String
        var testDescription: String { path }
    }

    struct ExpectedTask: Decodable, Sendable {
        let id: String
        let title: String
        let body: String
        let done: Bool
        let created_at: String
        let updated_at: String
        let blocked_by: [String]
        let discovered_from: String
        let session_id: String
    }

    struct ParseCase: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let fallback_id: String
        let markdown: String
        let canonical: String
        let expected: ExpectedTask
        var testDescription: String { name }
    }

    struct InvalidCase: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let markdown: String
        var testDescription: String { name }
    }

    struct Fixture: Decodable {
        let project_keys: [ProjectKeyCase]
        let parse_cases: [ParseCase]
        let invalid_cases: [InvalidCase]
    }

    private final class Anchor {}

    static let fixture: Fixture = {
        guard let url = Bundle(for: Anchor.self).url(forResource: "task_cases", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let fixture = try? JSONDecoder().decode(Fixture.self, from: data)
        else {
            return Fixture(project_keys: [], parse_cases: [], invalid_cases: [])
        }
        return fixture
    }()

    @Test func theFixtureLoads() {
        #expect(!Self.fixture.project_keys.isEmpty)
        #expect(!Self.fixture.parse_cases.isEmpty)
        #expect(!Self.fixture.invalid_cases.isEmpty)
    }

    @Test(arguments: fixture.project_keys)
    func projectKeyMatchesPython(_ testCase: ProjectKeyCase) {
        #expect(TaskStore.projectKey(for: testCase.path) == testCase.key)
    }

    @Test(arguments: fixture.parse_cases)
    func parseAndFormatMatchesPython(_ testCase: ParseCase) throws {
        let parsed = try TaskStore.parse(testCase.markdown, fallbackID: testCase.fallback_id)
        #expect(parsed.id == testCase.expected.id)
        #expect(parsed.title == testCase.expected.title)
        #expect(parsed.body == testCase.expected.body)
        #expect(!parsed.extra.contains { $0.key == "ready" })
        #expect(parsed.done == testCase.expected.done)
        #expect(parsed.createdAt == testCase.expected.created_at)
        #expect(parsed.updatedAt == testCase.expected.updated_at)
        #expect(parsed.blockedBy == testCase.expected.blocked_by)
        #expect(parsed.discoveredFrom == testCase.expected.discovered_from)
        #expect(parsed.sessionID == testCase.expected.session_id)

        let formatted = try TaskStore.format(parsed)
        #expect(formatted == testCase.canonical)
        let roundTripped = try TaskStore.format(TaskStore.parse(formatted))
        #expect(roundTripped == testCase.canonical)
    }

    @Test(arguments: fixture.invalid_cases)
    func invalidFilesThrow(_ testCase: InvalidCase) {
        #expect(throws: Error.self) {
            _ = try TaskStore.parse(testCase.markdown)
        }
    }

    /// The watcher polls only every 20 s, so a project directory created after it
    /// started (the first card ever) must still show up through the root watch.
    @Test @MainActor func watcherSeesAProjectDirectoryCreatedAfterItStarted() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-task-tests-\(UUID().uuidString)")
        let project = tmp.appendingPathComponent("repo")
        let root = tmp.appendingPathComponent("tasks")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let watcher = TaskWatcher(root: root)
        watcher.setProjects([project.path])
        let key = Paths.normalize(project.path)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(watcher.itemsByProject[key]?.isEmpty ?? true)

        _ = try TaskStore.create(projectPath: project.path, title: "First card", root: root)
        let deadline = Date().addingTimeInterval(10)
        while watcher.itemsByProject[key]?.first?.title != "First card", Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(watcher.itemsByProject[key]?.map(\.title) == ["First card"])

        // Later writes reach it through the project directory's own watch.
        _ = try TaskStore.create(projectPath: project.path, title: "Second card", root: root)
        let second = Date().addingTimeInterval(10)
        while watcher.itemsByProject[key]?.count != 2, Date() < second {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(watcher.itemsByProject[key]?.count == 2)
    }

    @Test func modelIsAnExtraFieldThatRoundTrips() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-task-tests-\(UUID().uuidString)")
        let project = tmp.appendingPathComponent("repo")
        let root = tmp.appendingPathComponent("tasks")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let created = try TaskStore.create(
            projectPath: project.path, title: "Pick a model", model: " anthropic:claude-x ", root: root)
        #expect(created.model == "anthropic:claude-x")
        let text = try TaskStore.format(created)
        #expect(text.contains("\nmodel: anthropic:claude-x\n"))
        var parsed = try TaskStore.parse(text)
        #expect(parsed.model == "anthropic:claude-x")

        parsed.model = "openai:gpt-y"
        #expect(parsed.extra.filter { $0.key == "model" }.count == 1)
        parsed.model = ""
        #expect(parsed.extra.isEmpty)
        #expect(try !TaskStore.format(parsed).contains("model:"))
    }

    @Test func diskCRUDAndBindSession() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-task-tests-\(UUID().uuidString)")
        let project = tmp.appendingPathComponent("repo")
        let root = tmp.appendingPathComponent("tasks")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let first = try TaskStore.create(projectPath: project.path, title: "First card", body: "Some details", root: root)
        let second = try TaskStore.create(
            projectPath: project.path, title: "Second card", blockedBy: [first.id], root: root
        )

        let listed = TaskStore.list(projectPath: project.path, root: root)
        #expect(Set(listed.map(\.id)) == [first.id, second.id])

        let bound = try TaskStore.bindSession("sess1234", id: first.id, projectPath: project.path, root: root)
        #expect(bound.sessionID == "sess1234")

        let finished = try TaskStore.setDone(true, id: first.id, projectPath: project.path, root: root)
        #expect(finished.done == true)

        let activeOnly = TaskStore.list(projectPath: project.path, includeDone: false, root: root)
        #expect(activeOnly.map(\.id) == [second.id])

        TaskStore.delete(id: second.id, projectPath: project.path, root: root)
        #expect(TaskStore.get(id: second.id, projectPath: project.path, root: root) == nil)
    }

    @Test func tmpAndPrivateTmpResolveToSameProjectDirectory() throws {
        let name = "pcode-symlink-test-\(UUID().uuidString)"
        let tmpPath = "/tmp/\(name)"
        let privateTmpPath = "/private/tmp/\(name)"
        try FileManager.default.createDirectory(atPath: privateTmpPath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: privateTmpPath) }

        let root = URL(fileURLWithPath: "/private/tmp/\(name)-root")
        let dirA = TaskStore.projectDirectory(for: tmpPath, root: root)
        let dirB = TaskStore.projectDirectory(for: privateTmpPath, root: root)
        #expect(dirA == dirB)
    }

    @Test func boardDerivesColumnsBlockersAndNeedsYouPriority() {
        let now = Date()
        let blocker = BoardTask(id: "blk00001", title: "Prerequisite", done: false)
        let blockedTask = BoardTask(id: "rdy00001", title: "Blocked card", done: false, blockedBy: ["blk00001"])
        let freeTask = BoardTask(id: "rdy00002", title: "Free card", done: false)
        let runningTask = BoardTask(id: "run00001", title: "Running task", done: false, sessionID: "s-run")
        let waitingTask = BoardTask(id: "wtn00001", title: "Waiting task", done: false, sessionID: "s-wait")
        let reviewTask = BoardTask(id: "rev00001", title: "Review task", done: false, sessionID: "s-rev")
        let doneTask = BoardTask(id: "don00001", title: "Merged task", done: true, sessionID: "s-done")

        let sessions: [BoardSessionSnapshot] = [
            BoardSessionSnapshot(
                sessionID: "s-run", paneID: UUID(), title: "Running task", activity: .running,
                failureReason: nil, isUnread: false, isOpenPane: true, isHosted: true,
                worktreeName: "pcode-s-run", planCompleted: 2, planTotal: 5, planHeadline: "Write tests",
                updatedDate: now
            ),
            BoardSessionSnapshot(
                sessionID: "s-wait", paneID: UUID(), title: "Waiting task", activity: .waiting,
                failureReason: nil, isUnread: false, isOpenPane: true, isHosted: true,
                worktreeName: "pcode-s-wait", planCompleted: 1, planTotal: 3, planHeadline: "Ask user",
                updatedDate: now.addingTimeInterval(-30)
            ),
            BoardSessionSnapshot(
                sessionID: "s-rev", paneID: nil, title: "Review task", activity: .idle,
                failureReason: nil, isUnread: true, isOpenPane: false, isHosted: true,
                worktreeName: "pcode-s-rev", planCompleted: 3, planTotal: 3, planHeadline: nil,
                updatedDate: now.addingTimeInterval(-10)
            ),
            // Untracked active session (started with ⌘N, not a task card)
            BoardSessionSnapshot(
                sessionID: "s-adhoc", paneID: UUID(), title: "Ad-hoc session", activity: .failed,
                failureReason: "Last turn failed", isUnread: false, isOpenPane: true, isHosted: false,
                worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil,
                updatedDate: now.addingTimeInterval(-5)
            ),
            // Old closed, read, idle session should NOT clutter Inbox.
            BoardSessionSnapshot(
                sessionID: "s-old", paneID: nil, title: "Old session", activity: .idle,
                failureReason: nil, isUnread: false, isOpenPane: false, isHosted: false,
                worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil,
                updatedDate: now.addingTimeInterval(-86400)
            ),
        ]

        let columns = TaskBoard.buildColumns(
            tasks: [blocker, blockedTask, freeTask, runningTask, waitingTask, reviewTask, doneTask],
            sessions: sessions
        )

        #expect(Set(columns[.backlog]?.compactMap(\.task?.id) ?? []) == ["blk00001", "rdy00001", "rdy00002"])
        let blockedCard = columns[.backlog]?.first { $0.task?.id == "rdy00001" }
        #expect(blockedCard?.isBlocked == true)
        #expect(blockedCard?.blockerTitles == ["Prerequisite"])

        #expect(columns[.running]?.map(\.task?.id) == ["run00001"])
        #expect(columns[.running]?.first?.planLabel == "2/5")

        // Inbox order: Waiting -> Failed (ad-hoc) -> Unread (reviewTask)
        #expect(columns[.needsYou]?.map(\.sessionID) == ["s-wait", "s-adhoc", "s-rev"])
        #expect(columns[.needsYou]?.first?.needsYouReason == .waiting)
        #expect(columns[.needsYou]?.last?.worktreeName == "pcode-s-rev")

        #expect(columns[.done]?.map(\.task?.id) == ["don00001"])

        // Starting a Backlog card moves it into Running immediately while the host boots.
        let starting = TaskBoard.buildColumns(
            tasks: [freeTask],
            sessions: [],
            startingTaskIDs: ["rdy00002"]
        )
        #expect(starting[.running]?.map(\.task?.id) == ["rdy00002"])
        #expect(starting[.backlog]?.isEmpty == true)
    }

    @Test func duplicateIDsBlockedByInjectionAndCaseInsensitiveLookup() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-task-sec-\(UUID().uuidString)")
        let project = tmp.appendingPathComponent("repo")
        let root = tmp.appendingPathComponent("tasks")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Frontmatter injection in blockedBy must be rejected.
        #expect(throws: Error.self) {
            _ = try TaskStore.create(
                projectPath: project.path,
                title: "Bad blocker",
                blockedBy: ["a1b2c3d4\nready: true"],
                root: root
            )
        }

        // Duplicate IDs across two files on disk must deduplicate without crashing.
        let dir = TaskStore.projectDirectory(for: project.path, root: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let card = "---\nid: abcd1234\ntitle: Original\nready: false\ndone: true\n---\n"
        try card.write(to: dir.appendingPathComponent("abcd1234.md"), atomically: true, encoding: .utf8)
        try card.write(to: dir.appendingPathComponent("abcd1234-copy.md"), atomically: true, encoding: .utf8)

        let listed = TaskStore.list(projectPath: project.path, root: root)
        #expect(listed.count == 1)
        let cols = TaskBoard.buildColumns(tasks: listed, sessions: [])
        #expect(cols[.done]?.count == 1)

        // Case-insensitive exact lookup works.
        #expect(TaskStore.get(id: "ABCD1234", projectPath: project.path, root: root)?.id == "abcd1234")

        // Reopening a Done card clears done, and the retired `ready:` key is not written back.
        let reopened = try TaskStore.setDone(false, id: "abcd1234", projectPath: project.path, root: root)
        #expect(reopened.done == false)
        let saved = try String(contentsOf: dir.appendingPathComponent("abcd1234.md"), encoding: .utf8)
        #expect(!saved.contains("ready:"))
    }

    @Test func taskDateFormatterParsesAndSummarizes() {
        let now = Date(timeIntervalSince1970: 1_764_730_000)
        let created = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600))
        let updatedSame = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3590))
        let updatedLater = ISO8601DateFormatter().string(from: now.addingTimeInterval(-120))

        #expect(TaskDateFormatter.parse("") == nil)
        #expect(TaskDateFormatter.parse("2026-12-03T02:54:33.123Z") != nil)

        let createdSummary = TaskDateFormatter.relativeSummary(
            createdAt: created,
            updatedAt: updatedSame,
            now: now
        )
        #expect(createdSummary?.label.hasPrefix("Created ") == true)

        let updatedSummary = TaskDateFormatter.relativeSummary(
            createdAt: created,
            updatedAt: updatedLater,
            now: now
        )
        #expect(updatedSummary?.label.hasPrefix("Updated ") == true)
    }

    @Test func markdownReaderBlockSpacingBindsHeadingsToSections() {
        let blocks = MarkdownReaderView.parseReaderBlocks("""
        Intro paragraph.

        ## Section Heading

        Body paragraph after heading.

        ```swift
        let x = 1
        ```
        """)
        #expect(blocks.count == 4)
        let beforeHeading = MarkdownReaderView.blockSpacing(after: blocks[0], before: blocks[1])
        let afterHeading = MarkdownReaderView.blockSpacing(after: blocks[1], before: blocks[2])
        let afterLast = MarkdownReaderView.blockSpacing(after: blocks[3], before: nil)

        #expect(beforeHeading > afterHeading)
        #expect(afterLast == 0)
        #expect(MarkdownReaderView.blockSpacings(blocks) == [
            beforeHeading, afterHeading,
            MarkdownReaderView.blockSpacing(after: blocks[2], before: blocks[3]), afterLast,
        ])
    }

    /// The open row goes to Read once read, and the next one slides under the resting pointer.
    @Test @MainActor func aRowMovedUnderAStillPointerOpensNoPeek() async throws {
        let first = PeekTarget.task(BoardTask(id: "aaaa1111", title: "A", body: "A"), projectPath: "/tmp/proj")
        let second = PeekTarget.task(BoardTask(id: "bbbb2222", title: "B", body: "B"), projectPath: "/tmp/proj")
        let controller = PeekController()
        var pointer = CGPoint(x: 100, y: 100)
        controller.pointerLocation = { pointer }
        controller.rowsMoveUnderPointer()
        controller.rowHoverChanged(first, hovering: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(controller.target == nil)
        // Pointing at a row oneself still opens it.
        pointer.y += 40
        controller.rowHoverChanged(first, hovering: false)
        controller.rowHoverChanged(second, hovering: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(controller.target == second)
    }

    @Test @MainActor func scrollingClosesHoverPeekAndWaitsForADwellOnTheRestingRow() async throws {
        let taskA = BoardTask(id: "aaaa1111", title: "Task A", body: "Body A")
        let taskB = BoardTask(id: "bbbb2222", title: "Task B", body: "Body B")
        let taskC = BoardTask(id: "cccc3333", title: "Task C", body: "Body C")
        let targetA = PeekTarget.task(taskA, projectPath: "/tmp/proj")
        let targetB = PeekTarget.task(taskB, projectPath: "/tmp/proj")
        let targetC = PeekTarget.task(taskC, projectPath: "/tmp/proj")
        let controller = PeekController()
        // A still pointer, independent of wherever the real mouse is.
        controller.pointerLocation = { CGPoint(x: 100, y: 100) }

        // A plain hover dwell opens an unpinned Peek.
        controller.rowHoverChanged(targetA, hovering: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(controller.target == targetA)
        #expect(!controller.pinned)

        // Scrolling closes it, and rows sliding under the pointer don't open or swap anything.
        controller.noteScroll()
        #expect(controller.isScrolling)
        #expect(controller.target == nil)
        controller.rowHoverChanged(targetA, hovering: false)
        controller.rowHoverChanged(targetB, hovering: true)
        controller.rowHoverChanged(targetB, hovering: false)
        controller.rowHoverChanged(targetC, hovering: true)
        controller.noteScroll()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(controller.target == nil)

        // Once scrolling settles, the resting row opens like any hover: not at once, but as
        // soon as the pointer is seen resting.
        controller.scrollDidSettle()
        #expect(!controller.isScrolling)
        #expect(controller.target == nil)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(controller.target == targetC)

        // A small nudge that leaves the pointer on the open row reopens it at once.
        controller.noteScroll()
        #expect(controller.target == nil)
        controller.scrollDidSettle()
        #expect(controller.target == targetC)

        // A pinned (menu-opened) Peek survives scrolling.
        controller.peekFromMenu(targetA)
        controller.noteScroll()
        #expect(controller.target == targetA)
        controller.scrollDidSettle()
    }

    private final class PeekClock {
        var time: TimeInterval = 100
        private var queue: [(id: Int, fireAt: TimeInterval, work: DispatchWorkItem)] = []
        private var nextID = 0

        func attach(to controller: PeekController) {
            controller.now = { [weak self] in self?.time ?? 0 }
            controller.scheduleAfter = { [weak self] delay, work in
                guard let self else { return }
                self.nextID += 1
                self.queue.append((self.nextID, self.time + delay, work))
            }
        }

        func advance(by delta: TimeInterval) {
            let target = time + delta
            while true {
                queue.removeAll { $0.work.isCancelled }
                guard let nextIndex = queue.indices.min(by: { lhs, rhs in
                    if queue[lhs].fireAt != queue[rhs].fireAt {
                        return queue[lhs].fireAt < queue[rhs].fireAt
                    }
                    return queue[lhs].id < queue[rhs].id
                }) else {
                    break
                }
                let item = queue[nextIndex]
                guard item.fireAt <= target + 1e-9 else { break }
                queue.remove(at: nextIndex)
                time = max(time, item.fireAt)
                if !item.work.isCancelled {
                    item.work.perform()
                }
            }
            time = target
        }
    }

    @Test @MainActor func splitPeekShortcutsFollowFocusNotPinning() {
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        controller.pointerLocation = { CGPoint(x: 100, y: 100) }
        let row = PeekTarget(sessionID: "live", title: "Live", subtitle: nil, directory: "/tmp",
                                  turnsHint: nil, updatedDate: nil, isOpen: true, paneID: UUID(), info: nil)
        controller.rowHoverChanged(row, hovering: true)
        clock.advance(by: 0.2)
        #expect(controller.composerShortcutTarget(activeOwnsFocus: true) == row) // Floating
        controller.placement = PeekPlacement(drawerWidth: 480, leadingReserve: 488)
        #expect(controller.composerShortcutTarget(activeOwnsFocus: true) == nil)
        controller.engage()
        #expect(controller.composerShortcutTarget(activeOwnsFocus: true) == nil)
        #expect(controller.composerShortcutTarget(activeOwnsFocus: false) == row)
        #expect(controller.composerShortcutTarget(activeOwnsFocus: true) == nil)
        // Over the conversation, Peek is what the shortcuts act on.
        controller.placement = PeekPlacement(drawerWidth: 480)
        #expect(controller.composerShortcutTarget(activeOwnsFocus: true) == row)
    }

    @Test @MainActor func leavingADrawerDoesNotTakeFocusFromThePanelBesideIt() {
        for (placement, restores) in [(PeekPlacement(), 1), (PeekPlacement(drawerWidth: 480), 0),
                                      (PeekPlacement(drawerWidth: 480, leadingReserve: 488), 0)] {
            let clock = PeekClock()
            let controller = PeekController()
            clock.attach(to: controller)
            var pointer = CGPoint(x: 100, y: 100)
            controller.pointerLocation = { pointer }
            let row = PeekTarget(sessionID: "saved", title: "Saved", subtitle: nil, directory: "/tmp",
                                      turnsHint: nil, updatedDate: nil, isOpen: false, paneID: nil, info: nil)
            controller.rowHoverChanged(row, hovering: true)
            clock.advance(by: 0.2)
            #expect(controller.target == row)
            controller.placement = placement
            var restored = 0
            controller.onRestoreFocus = { restored += 1 }
            pointer.y += 20
            controller.rowHoverChanged(row, hovering: false)
            clock.advance(by: 2)
            #expect(controller.target == nil)
            #expect(restored == restores)
        }
    }

    @Test @MainActor func splitPeekBridgesNearbyHoversAndShortScrollsButNotExplicitDismissal() {
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 100, y: 100)
        controller.pointerLocation = { pointer }
        let rows = (0..<3).map { i in
            PeekTarget(sessionID: "s\(i)", title: "S\(i)", subtitle: nil, directory: "/tmp",
                            turnsHint: nil, updatedDate: nil, isOpen: true, paneID: UUID(), info: nil)
        }
        controller.rowHoverChanged(rows[0], hovering: true)
        clock.advance(by: 0.2)
        controller.placement = PeekPlacement(drawerWidth: 480, leadingReserve: 488)
        var closes = 0
        controller.onTargetChange = { [weak controller] in if controller?.target == nil { closes += 1 } }
        pointer.y += 20
        controller.rowHoverChanged(rows[0], hovering: false)
        clock.advance(by: 0.35)
        #expect(controller.target == rows[0])
        controller.rowHoverChanged(rows[1], hovering: true)
        clock.advance(by: 0.2)
        #expect(controller.target == rows[1])
        controller.noteScroll()
        pointer.y += 20
        controller.rowHoverChanged(rows[1], hovering: false)
        controller.rowHoverChanged(rows[2], hovering: true)
        clock.advance(by: 0.5)
        #expect(controller.target == rows[2])
        #expect(closes == 0)

        // Continuous scrolling still closes the old card. A new hover can be pinned or
        // closed explicitly without waiting for the debounce timer.
        for _ in 0..<5 {
            controller.noteScroll()
            clock.advance(by: 0.1)
        }
        #expect(controller.target == nil)
        clock.advance(by: 0.4)
        #expect(controller.target == rows[2])
        pointer.y += 20
        controller.rowHoverChanged(rows[2], hovering: false)
        controller.engage()
        clock.advance(by: 0.6)
        #expect(controller.target == rows[2])
        controller.dismiss()
        #expect(controller.target == nil)
        controller.rowHoverChanged(rows[0], hovering: true)
        clock.advance(by: 0.2)
        pointer.y += 20
        controller.rowHoverChanged(rows[0], hovering: false)
        clock.advance(by: PeekController.splitCloseGrace)
        #expect(controller.target == nil)
    }

    @Test @MainActor func rowsMovingUnderARestingPointerKeepThePeekBeingRead() {
        let rows = (0..<4).map { i in
            PeekTarget(sessionID: "s\(i)", title: "S\(i)", subtitle: nil, directory: "/tmp",
                            turnsHint: nil, updatedDate: nil, isOpen: true, paneID: UUID(), info: nil)
        }
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 100, y: 500)
        controller.pointerLocation = { pointer }
        func openFirst() {
            controller.dismiss(restoreFocus: false)
            controller.rowHoverChanged(rows[0], hovering: true)
            clock.advance(by: 0.2)
            #expect(controller.target == rows[0])
        }
        // Sessions change state and other rows slide under the pointer, in either event order.
        func shiftRows() {
            controller.rowHoverChanged(rows[0], hovering: false)
            controller.rowHoverChanged(rows[1], hovering: true)
            clock.advance(by: 1)
            controller.rowHoverChanged(rows[2], hovering: true)
            controller.rowHoverChanged(rows[1], hovering: false)
            clock.advance(by: 1)
            #expect(controller.target == rows[0])
        }

        // Nudging the pointer keeps the card; really moving picks up the row it is on.
        openFirst()
        shiftRows()
        pointer.y -= 8
        controller.notePointerMoved()
        clock.advance(by: 1)
        #expect(controller.target == rows[0])
        pointer.y -= 20
        clock.advance(by: 0.06)
        #expect(controller.target == rows[2])

        // The row leaves with nothing in its place: the card stays, then closes on leaving.
        openFirst()
        controller.rowHoverChanged(rows[0], hovering: false)
        clock.advance(by: 2)
        #expect(controller.target == rows[0])
        pointer.y -= 40
        clock.advance(by: 0.5)
        #expect(controller.target == nil)

        // Gliding to the card after a shift keeps it, and leaving the card closes it.
        openFirst()
        shiftRows()
        for _ in 0..<6 {
            pointer.x += 20
            clock.advance(by: 0.03)
            controller.notePointerMoved()
        }
        controller.rowHoverChanged(rows[2], hovering: false)
        controller.overlayHoverChanged(true)
        clock.advance(by: 1)
        #expect(controller.target == rows[0])
        controller.overlayHoverChanged(false)
        clock.advance(by: 0.5)
        #expect(controller.target == nil)

        // The peeked row coming back under the pointer ends the hold.
        openFirst()
        shiftRows()
        controller.rowHoverChanged(rows[2], hovering: false)
        controller.rowHoverChanged(rows[0], hovering: true)
        pointer.y -= 20
        controller.rowHoverChanged(rows[0], hovering: false)
        controller.rowHoverChanged(rows[3], hovering: true)
        #expect(controller.target == rows[3])

        // Option still asks for the row now under the pointer.
        openFirst()
        shiftRows()
        controller.handleFlagsChanged(.option)
        #expect(controller.target == rows[2])
        controller.handleFlagsChanged([])

        // Moving through a context menu doesn't swap the card behind it.
        openFirst()
        shiftRows()
        controller.canOpenOnHover = { false }
        pointer.y -= 40
        clock.advance(by: 0.5)
        #expect(controller.target == rows[0])
        controller.canOpenOnHover = nil
        clock.advance(by: 0.06)
        #expect(controller.target == rows[2])

        // An ordinary move whose exit arrives late doesn't hold the row it moved to.
        openFirst()
        pointer.y -= 20
        controller.rowHoverChanged(rows[1], hovering: true)
        #expect(controller.target == rows[1])
        clock.advance(by: 0.1)
        controller.rowHoverChanged(rows[0], hovering: false)
        pointer.y += 10
        controller.rowHoverChanged(rows[1], hovering: false)
        controller.rowHoverChanged(rows[0], hovering: true)
        #expect(controller.target == rows[0])

        // Nor does backing out of a row right after switching to it.
        openFirst()
        pointer.y -= 20
        controller.rowHoverChanged(rows[0], hovering: false)
        controller.rowHoverChanged(rows[1], hovering: true)
        #expect(controller.target == rows[1])
        clock.advance(by: 0.03)
        pointer.y += 1
        controller.rowHoverChanged(rows[1], hovering: false)
        clock.advance(by: 0.5)
        #expect(controller.target == nil)

        // Scrolling moves the rows on purpose, so it still closes the card.
        openFirst()
        shiftRows()
        controller.noteScroll()
        #expect(controller.target == nil)
    }

    @Test @MainActor func hoverOpensOnRestAndSweepsDebounceAfterTwoFreeSwitches() {
        let targets = (0..<8).map { i in
            PeekTarget.task(BoardTask(id: "task\(i)aaaa", title: "T\(i)", body: ""), projectPath: "/tmp/proj")
        }
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 100, y: 100)
        controller.pointerLocation = { pointer }

        // A fresh resting hover opens at minOpenDelay (0.12 s), well before the 0.45 s cap.
        controller.rowHoverChanged(targets[0], hovering: true)
        clock.advance(by: 0.09)
        #expect(controller.target == nil)
        clock.advance(by: 0.03)
        #expect(controller.target == targets[0])
        controller.dismiss(restoreFocus: false)

        // A pointer that keeps moving stays closed early, then hits the hoverDwellDelay cap.
        controller.rowHoverChanged(targets[0], hovering: true)
        for _ in 0..<8 {
            pointer.y += 10
            clock.advance(by: 0.03)
        }
        #expect(controller.target == nil)
        for _ in 0..<8 {
            pointer.y += 10
            clock.advance(by: 0.03)
        }
        #expect(controller.target == targets[0])

        // The first two switches are instant.
        pointer.y += 20
        controller.rowHoverChanged(targets[0], hovering: false)
        controller.rowHoverChanged(targets[1], hovering: true)
        #expect(controller.target == targets[1])
        pointer.y += 20
        controller.rowHoverChanged(targets[1], hovering: false)
        controller.rowHoverChanged(targets[2], hovering: true)
        #expect(controller.target == targets[2])

        // A third in quick succession is a sweep: rows crossed without resting never show.
        pointer.y += 20
        controller.rowHoverChanged(targets[2], hovering: false)
        controller.rowHoverChanged(targets[3], hovering: true)
        #expect(controller.target == targets[2])
        pointer.y += 20
        clock.advance(by: 0.03)
        #expect(controller.target == targets[2])
        pointer.y += 20
        controller.rowHoverChanged(targets[3], hovering: false)
        controller.rowHoverChanged(targets[4], hovering: true)
        #expect(controller.target == targets[2])
        // The row the pointer stops on swaps in after restSamples (3 × 0.03 s).
        clock.advance(by: 0.06)
        #expect(controller.target == targets[2])
        clock.advance(by: 0.03)
        #expect(controller.target == targets[4])

        // A pause past switchWindow refills the allowance, so the next switch is instant again.
        clock.advance(by: 0.65)
        pointer.y += 20
        controller.rowHoverChanged(targets[4], hovering: false)
        controller.rowHoverChanged(targets[5], hovering: true)
        #expect(controller.target == targets[5])

        // Exhaust the allowance again, then verify dismiss() resets it.
        pointer.y += 20
        controller.rowHoverChanged(targets[5], hovering: false)
        controller.rowHoverChanged(targets[6], hovering: true)
        #expect(controller.target == targets[6])
        controller.dismiss(restoreFocus: false)

        // Pressing ⌥ mid-rest opens immediately instead of restarting a wait.
        controller.rowHoverChanged(targets[6], hovering: true)
        clock.advance(by: 0.06)
        #expect(controller.target == nil)
        controller.handleFlagsChanged(.option)
        #expect(controller.target == targets[6])
        controller.handleFlagsChanged([])

        // After dismiss(), two fresh switches are instant again.
        pointer.y += 20
        controller.rowHoverChanged(targets[6], hovering: false)
        controller.rowHoverChanged(targets[7], hovering: true)
        #expect(controller.target == targets[7])
    }

    @Test @MainActor func restTimerDoesNotRetainControllerAndEngageCancelsPendingSweep() {
        let targets = (0..<5).map { i in
            PeekTarget.task(BoardTask(id: "leak\(i)aaaa", title: "L\(i)", body: ""), projectPath: "/tmp/proj")
        }
        let clock = PeekClock()
        weak var weakController: PeekController?

        do {
            let controller = PeekController()
            weakController = controller
            clock.attach(to: controller)
            var pointer = CGPoint(x: 50, y: 50)
            controller.pointerLocation = { pointer }

            // Start a rest timer, then let the controller go out of scope mid-tick.
            controller.rowHoverChanged(targets[0], hovering: true)
            clock.advance(by: 0.03)
            #expect(controller.target == nil)
        }
        #expect(weakController == nil)

        // Engaging mid-sweep pins the current card, cancels the pending swap, and does not leak.
        do {
            let controller = PeekController()
            weakController = controller
            clock.attach(to: controller)
            var pointer = CGPoint(x: 50, y: 50)
            controller.pointerLocation = { pointer }

            controller.rowHoverChanged(targets[0], hovering: true)
            clock.advance(by: 0.12)
            #expect(controller.target == targets[0])
            // Spend the two free switches.
            pointer.y += 20
            controller.rowHoverChanged(targets[0], hovering: false)
            controller.rowHoverChanged(targets[1], hovering: true)
            pointer.y += 20
            controller.rowHoverChanged(targets[1], hovering: false)
            controller.rowHoverChanged(targets[2], hovering: true)
            // Start a debounced sweep timer on targets[3], then engage on targets[2].
            pointer.y += 20
            controller.rowHoverChanged(targets[2], hovering: false)
            controller.rowHoverChanged(targets[3], hovering: true)
            controller.engage()
            controller.rowHoverChanged(targets[4], hovering: true)
            clock.advance(by: 0.5)
            #expect(controller.target == targets[2])
            #expect(controller.pinned)
        }
        #expect(weakController == nil)
    }

    @Test func taskPeekTargetEqualityAndControllerState() {
        let taskA = BoardTask(id: "aaaa1111", title: "Task A", body: "Body A")
        let taskB = BoardTask(id: "bbbb2222", title: "Task B", body: "Body B")

        let targetA1 = PeekTarget.task(taskA, projectPath: "/tmp/proj")
        let targetA2 = PeekTarget.task(taskA, projectPath: "/tmp/proj")
        let targetB = PeekTarget.task(taskB, projectPath: "/tmp/proj")
        let targetOtherProj = PeekTarget.task(taskA, projectPath: "/tmp/other")

        #expect(targetA1 == targetA2)
        #expect(targetA1 != targetB)
        #expect(targetA1 != targetOtherProj)

        let controller = PeekController()
        controller.peekFromMenu(targetA1)
        #expect(controller.target == targetA1)
        #expect(controller.pinned == true)

        // Row disappearing while pinned (e.g. Mark Done / list collapse) keeps the pinned card open.
        controller.rowHoverEnded(taskID: taskA.id, projectPath: "/tmp/proj")
        #expect(controller.target == targetA1)

        // Explicit deletion clears the peek.
        controller.clearHover(taskID: taskA.id, projectPath: "/tmp/proj")
        #expect(controller.target == nil)
    }

    @Test @MainActor func movingRightwardToPeekHoldsCardAcrossNeighborRowsAndGaps() {
        let targets = (0..<5).map { i in
            PeekTarget.task(BoardTask(id: "aim\(i)aaaa", title: "A\(i)", body: ""), projectPath: "/tmp/proj")
        }
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 100, y: 500)
        controller.pointerLocation = { pointer }

        // Open targets[0] by resting on it.
        controller.rowHoverChanged(targets[0], hovering: true)
        clock.advance(by: 0.12)
        #expect(controller.target == targets[0])

        // Move diagonally right-and-down across targets[1] and targets[2] toward the Peek card:
        // Peek stays locked on targets[0] even though freeSwitches has not been spent.
        clock.advance(by: 1.0) // Pause reading targets[0], then start moving right.
        pointer = CGPoint(x: 125, y: 486)
        controller.notePointerMoved()
        controller.rowHoverChanged(targets[0], hovering: false)
        controller.rowHoverChanged(targets[1], hovering: true)
        #expect(controller.target == targets[0])

        // Keep gliding diagonally rightward across targets[1] and targets[2] into the card.
        clock.advance(by: 0.03)
        pointer = CGPoint(x: 155, y: 470)
        controller.notePointerMoved()
        controller.rowHoverChanged(targets[1], hovering: false)
        controller.rowHoverChanged(targets[2], hovering: true)
        #expect(controller.target == targets[0])

        clock.advance(by: 0.03)
        pointer = CGPoint(x: 200, y: 446)
        controller.notePointerMoved()
        controller.rowHoverChanged(targets[2], hovering: false)
        clock.advance(by: 0.05)
        pointer = CGPoint(x: 260, y: 416)
        controller.overlayHoverChanged(true)
        clock.advance(by: 0.5)
        #expect(controller.target == targets[0])

        // Moving left back from the Peek card onto another row switches immediately.
        pointer = CGPoint(x: 220, y: 416)
        controller.overlayHoverChanged(false)
        clock.advance(by: 0.03)
        pointer = CGPoint(x: 160, y: 416)
        controller.rowHoverChanged(targets[2], hovering: true)
        #expect(controller.target == targets[2])

        // Moving straight down (with slight horizontal drift) switches immediately too.
        clock.advance(by: 0.03)
        pointer = CGPoint(x: 165, y: 384)
        controller.rowHoverChanged(targets[2], hovering: false)
        controller.rowHoverChanged(targets[3], hovering: true)
        #expect(controller.target == targets[3])
    }

    @Test @MainActor func aimProtectedSwitchSettlesWhenPointerStopsAndSlowGlideStaysProtected() {
        let targets = (0..<3).map { i in
            PeekTarget.task(BoardTask(id: "settle\(i)a", title: "S\(i)", body: ""), projectPath: "/tmp/proj")
        }
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 100, y: 500)
        controller.pointerLocation = { pointer }

        controller.rowHoverChanged(targets[0], hovering: true)
        clock.advance(by: 0.12)
        #expect(controller.target == targets[0])

        // Cross into targets[1] diagonally rightward, then actually stop on targets[1]:
        // it should hold initially and swap in once the pointer rests (3 × 0.03 s).
        clock.advance(by: 0.03)
        pointer = CGPoint(x: 120, y: 490)
        controller.rowHoverChanged(targets[0], hovering: false)
        controller.rowHoverChanged(targets[1], hovering: true)
        #expect(controller.target == targets[0])

        clock.advance(by: 0.06)
        #expect(controller.target == targets[0])
        clock.advance(by: 0.03)
        #expect(controller.target == targets[1])

        // Slow steady rightward glide (2 pt per 30 ms tick, under restDistance) across targets[2]
        // should NOT falsely count as resting while still progressing rightward.
        clock.advance(by: 0.03)
        pointer = CGPoint(x: 132, y: 486)
        controller.rowHoverChanged(targets[1], hovering: false)
        controller.rowHoverChanged(targets[2], hovering: true)
        #expect(controller.target == targets[1])

        for _ in 0..<5 {
            pointer.x += 2
            pointer.y -= 0.5
            clock.advance(by: 0.03)
            #expect(controller.target == targets[1])
        }

        // Entering the overlay cancels the deferred switch and keeps targets[1] open.
        controller.rowHoverChanged(targets[2], hovering: false)
        controller.overlayHoverChanged(true)
        clock.advance(by: 0.5)
        #expect(controller.target == targets[1])
    }

    @Test @MainActor func closeGraceExtendsWhileMovingTowardPeekButNotWhenLeavingOverlay() {
        let target = PeekTarget.task(BoardTask(id: "grace001", title: "G", body: ""), projectPath: "/tmp/proj")
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 80, y: 400)
        controller.pointerLocation = { pointer }

        controller.rowHoverChanged(target, hovering: true)
        clock.advance(by: 0.12)
        #expect(controller.target == target)

        // Leave the row into sidebar dead space (e.g. selected row / header / resize handle)
        // and keep moving steadily rightward past hoverCloseGrace (0.22 s).
        pointer = CGPoint(x: 100, y: 392)
        controller.rowHoverChanged(target, hovering: false)
        // Cross a wide centered card's 750 pt gutter at 500 pt/s.
        for _ in 0..<25 {
            clock.advance(by: 0.06)
            pointer.x += 30
            pointer.y -= 4
            controller.notePointerMoved()
            #expect(controller.target == target)
        }
        // Arriving at the Peek card keeps it open.
        controller.overlayHoverChanged(true)
        clock.advance(by: 0.5)
        #expect(controller.target == target)

        // Leaving the Peek card rightward (into the dimmed backdrop) must NOT extend close grace:
        // it dismisses right at hoverCloseGrace (0.22 s).
        pointer.x += 30
        controller.overlayHoverChanged(false)
        for _ in 0..<3 {
            clock.advance(by: 0.06)
            pointer.x += 25
            controller.notePointerMoved()
        }
        #expect(controller.target == target)
        clock.advance(by: 0.05)
        #expect(controller.target == nil)

        // Leaving a row rightward and then stopping in empty space dismisses promptly once still.
        pointer = CGPoint(x: 80, y: 400)
        controller.rowHoverChanged(target, hovering: true)
        clock.advance(by: 0.12)
        #expect(controller.target == target)
        pointer = CGPoint(x: 110, y: 396)
        controller.rowHoverChanged(target, hovering: false)
        clock.advance(by: 0.23)
        #expect(controller.target == nil)
    }

    @Test @MainActor func aimProtectionHandlesHighPollingRatesBriefHesitationsCapsAndOutOfOrderHovers() {
        let targets = (0..<4).map { i in
            PeekTarget.task(BoardTask(id: "edge\(i)aaa", title: "E\(i)", body: ""), projectPath: "/tmp/proj")
        }
        let clock = PeekClock()
        let controller = PeekController()
        clock.attach(to: controller)
        var pointer = CGPoint(x: 80, y: 500)
        controller.pointerLocation = { pointer }

        // 1. High-polling-rate (1000 Hz) rightward burst (>64 samples in 0.16 s), then turning
        // straight down: coalescing keeps the recent window fresh so vertical motion switches at once.
        controller.rowHoverChanged(targets[0], hovering: true)
        clock.advance(by: 0.12)
        #expect(controller.target == targets[0])
        for _ in 0..<120 {
            clock.advance(by: 0.001)
            pointer.x += 0.5
            controller.notePointerMoved()
        }
        for _ in 0..<80 {
            clock.advance(by: 0.001)
            pointer.y -= 0.5
            controller.notePointerMoved()
        }
        controller.rowHoverChanged(targets[0], hovering: false)
        controller.rowHoverChanged(targets[1], hovering: true)
        #expect(controller.target == targets[1])

        // 2. Slow rightward glide across targets[2] with a 1-tick hesitation must NOT pre-fill
        // stillSamples and fire immediately on a brief pause.
        clock.advance(by: 0.03)
        pointer.x += 12
        pointer.y -= 4
        controller.rowHoverChanged(targets[1], hovering: false)
        controller.rowHoverChanged(targets[2], hovering: true)
        #expect(controller.target == targets[1])
        for _ in 0..<4 {
            pointer.x += 2
            pointer.y -= 0.5
            clock.advance(by: 0.03)
            #expect(controller.target == targets[1])
        }
        // One 30 ms hesitation (pointer still), then resume gliding rightward: still holds targets[1].
        clock.advance(by: 0.03)
        #expect(controller.target == targets[1])
        pointer.x += 2
        clock.advance(by: 0.03)
        #expect(controller.target == targets[1])

        // 3. Continuous rightward motion inside one row eventually hits aimSwitchMaxDelay (0.75 s).
        for _ in 0..<25 {
            pointer.x += 5
            clock.advance(by: 0.03)
        }
        #expect(controller.target == targets[2])

        // 4. Out-of-order hovers: row enter before previous row exit, and overlay enter before row exit.
        clock.advance(by: 0.03)
        pointer.x += 15
        pointer.y -= 4
        controller.rowHoverChanged(targets[3], hovering: true)
        controller.rowHoverChanged(targets[2], hovering: false)
        #expect(controller.target == targets[2])
        controller.overlayHoverChanged(true)
        controller.rowHoverChanged(targets[3], hovering: false)
        clock.advance(by: 0.5)
        #expect(controller.target == targets[2])

        // 5. Continuous rightward motion in dead space dismisses at aimCloseMaxGrace (1.55 s) without overshoot.
        controller.overlayHoverChanged(false)
        controller.rowHoverChanged(targets[2], hovering: true)
        clock.advance(by: 0.03)
        pointer.x += 15
        controller.rowHoverChanged(targets[2], hovering: false)
        for _ in 0..<25 {
            clock.advance(by: 0.06)
            pointer.x += 15
            controller.notePointerMoved()
        }
        #expect(controller.target == targets[2])
        // At 1.50 s elapsed, advance to the exact 1.55 s ceiling.
        clock.advance(by: 0.05)
        #expect(controller.target == nil)
    }

    @Test @MainActor
    func boardHeaderLayoutFitsSingleRowWhenWideAndStacksWhenNarrow() {
        final class FrameRecorder {
            var leading: CGRect = .zero
            var trailing: CGRect = .zero
        }

        func measure(
            width: CGFloat,
            alignTrailingToTrailingEdge: Bool = true,
            trailingMinWidth: CGFloat = 200,
            trailingIdealWidth: CGFloat = 250
        ) -> (size: CGSize, leading: CGRect, trailing: CGRect) {
            let recorder = FrameRecorder()
            let view = BoardHeaderLayout(
                horizontalSpacing: 12,
                verticalSpacing: 8,
                alignTrailingToTrailingEdge: alignTrailingToTrailingEdge
            ) {
                Color.clear
                    .frame(width: 200, height: 24)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("hdr")) } action: { recorder.leading = $0 }
                Color.clear
                    .frame(minWidth: trailingMinWidth, idealWidth: trailingIdealWidth, maxWidth: 300, minHeight: 24, maxHeight: 24)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("hdr")) } action: { recorder.trailing = $0 }
            }
            .coordinateSpace(name: "hdr")
            .frame(width: width, alignment: .topLeading)

            let controller = NSHostingController(rootView: view)
            let size = controller.sizeThatFits(in: CGSize(width: width, height: 400))
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: max(size.height, 40)),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = controller.view
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return (size, recorder.leading, recorder.trailing)
        }

        // 1. Wide container: single row, trailing flush to right edge.
        let wide = measure(width: 600)
        #expect(abs(wide.size.height - 24) < 0.5)
        #expect(abs(wide.leading.minX - 0) < 0.5)
        #expect(abs(wide.trailing.maxX - 600) < 0.5)
        #expect(abs(wide.leading.minY - wide.trailing.minY) < 0.5)

        // 2. Tight container where trailing's flexible width still fits: stays on one row.
        let tightSingle = measure(width: 430, trailingMinWidth: 160, trailingIdealWidth: 250)
        #expect(abs(tightSingle.size.height - 24) < 0.5)
        #expect(abs(tightSingle.trailing.maxX - 430) < 0.5)
        #expect(tightSingle.trailing.minX >= tightSingle.leading.maxX + 11.5)

        // 3. Narrow container below minimum single-row width: stacks cleanly on two rows.
        let narrow = measure(width: 350, trailingMinWidth: 160, trailingIdealWidth: 250)
        #expect(abs(narrow.size.height - 56) < 0.5)
        #expect(abs(narrow.leading.minY - 0) < 0.5)
        #expect(abs(narrow.trailing.minY - 32) < 0.5)

        // 4. Identity mode (alignTrailingToTrailingEdge == false): keeps trailing beside leading.
        let inline = measure(width: 600, alignTrailingToTrailingEdge: false)
        #expect(abs(inline.size.height - 24) < 0.5)
        #expect(abs(inline.trailing.minX - 212) < 0.5)

        // 5. Minimum-size query reports stacked width, not the single-row sum.
        let minController = NSHostingController(rootView: BoardHeaderLayout(horizontalSpacing: 12, verticalSpacing: 8) {
            Color.clear.frame(width: 200, height: 24)
            Color.clear.frame(minWidth: 160, idealWidth: 250, maxWidth: 300, minHeight: 24, maxHeight: 24)
        })
        let minSize = minController.sizeThatFits(in: CGSize(width: 0, height: 400))
        #expect(minSize.width <= 200.5)
    }

    @Test @MainActor
    func boardHeaderTitleAndPillStaySingleLineAtNarrowWidths() {
        final class HeightRecorder {
            var titleHeight: CGFloat = 0
            var pillHeight: CGFloat = 0
        }

        for containerWidth in [1100.0, 840.0, 620.0, 440.0] as [CGFloat] {
            let recorder = HeightRecorder()
            let view = BoardHeaderLayout(horizontalSpacing: 12, verticalSpacing: 8) {
                BoardHeaderLayout(horizontalSpacing: 10, verticalSpacing: 6, alignTrailingToTrailingEdge: false) {
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "rectangle.3.group")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Board")
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { recorder.titleHeight = $0 }
                        }
                        .fixedSize()
                        .layoutPriority(2)

                        Text("async-coder")
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    HStack(spacing: 4) {
                        Circle().frame(width: 6, height: 6)
                        Text("2 in Inbox")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { recorder.pillHeight = $0 }
                }
                HStack(spacing: 0) {
                    Color.clear
                        .frame(minWidth: 96, idealWidth: 140, maxWidth: 220, minHeight: 24, maxHeight: 24)
                    Spacer(minLength: 8)
                    Color.clear
                        .frame(width: 340, height: 24)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(width: containerWidth, alignment: .topLeading)

            let controller = NSHostingController(rootView: view)
            let size = controller.sizeThatFits(in: CGSize(width: containerWidth, height: 400))
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: containerWidth, height: max(size.height, 40)),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = controller.view
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            // Single-line 14pt text is ~17pt tall; wrapped "Bo/ar/d" was ~51pt tall.
            #expect(recorder.titleHeight > 0 && recorder.titleHeight < 24, "title wrapped at width \(containerWidth): height=\(recorder.titleHeight)")
            #expect(recorder.pillHeight > 0 && recorder.pillHeight < 26, "pill wrapped at width \(containerWidth): height=\(recorder.pillHeight)")
        }
    }
}

// MARK: - Board lanes, task sources, and task Markdown

extension TaskStoreTests {
    private static func counts(
        backlog: Int = 0, running: Int = 0, inbox: Int = 0, done: Int = 0
    ) -> [TaskColumn: Int] {
        [.backlog: backlog, .running: running, .needsYou: inbox, .done: done]
    }

    @Test func cardPreviewStripsMarkdownToPlainText() {
        #expect(BoardTask.plainPreviewLine("## Plan") == "Plan")
        #expect(BoardTask.plainPreviewLine("> **Note:** see `make test`") == "Note: see make test")
        #expect(BoardTask.plainPreviewLine("- [ ] Check [the docs](https://example.com) first") == "Check the docs first")
        #expect(BoardTask.plainPreviewLine("1. Do *this* and ~~that~~") == "Do this and that")
        #expect(BoardTask.plainPreviewLine("keep snake_case_names and 2 * 3 * 4") == "keep snake_case_names and 2 * 3 * 4")
        #expect(BoardTask.plainPreviewLine("#hashtag stays") == "#hashtag stays")
        // Code-like text that merely contains emphasis markers is left alone.
        for literal in ["Lint src/**/*.swift", "Fix __init__ in models.py", "rename my__var__x",
                        "pass **kw through", "def f(*args, **kwargs)", "a ** b ** c"] {
            #expect(BoardTask.plainPreviewLine(literal) == literal, "\(literal)")
        }
        #expect(BoardTask.plainPreviewLine("__Very important__ and **bold**") == "Very important and bold")
        for empty in ["", "   ", "---", "* * *", "```swift", "#", "> "] {
            #expect(BoardTask.plainPreviewLine(empty) == nil, "\(empty)")
        }
        let task = BoardTask(id: "t", title: "Fix", body: "\n## Plan\n- step one")
        #expect(task.bodyPreview == "Plan")
        #expect(BoardTask(id: "t", title: "Fix", body: "```\ncode\n```").bodyPreview == "code")
    }

    @Test @MainActor func boardSearchMatchesRawNotesAndPlainPreviewsOutsideBacklog() {
        let body = "\r\n---\u{2028}```swift\r## 🚀 Check [the docs](https://example.com) **today**\nAppendix"
        let task = BoardTask(id: "t", title: "Fix", body: body, done: true)
        let columns = TaskBoard.buildColumns(tasks: [task], sessions: [])
        #expect(task.bodyPreview == "🚀 Check the docs today")
        let filter = BoardFilter()
        #expect(filter.filteredColumns(columns) == columns)
        for query in [" CHECK the docs TODAY ", "example.com", "appendix"] {
            filter.search = query
            #expect(filter.filteredColumns(columns)[.done]?.first?.task == task)
        }
        filter.search = "absent"
        #expect(filter.filteredColumns(columns)[.done]?.isEmpty == true)
    }

    @Test @MainActor func filteredOutLanesSayNoMatchInsteadOfTheEmptyLaneHint() {
        for column in TaskColumn.allCases {
            #expect(BoardView.emptyColumnHint(column, filtering: true) == "No matching cards.")
            #expect(BoardView.emptyColumnHint(column, filtering: false) != "No matching cards.")
        }
        #expect(BoardView.emptyColumnHint(.running, filtering: false) == "Drag a Backlog card here to start.")
    }

    @Test func wideBoardKeepsEveryLaneSideBySide() {
        let layout = BoardLaneLayout.plan(width: 1000, counts: Self.counts(backlog: 3), selected: nil)
        #expect(layout.mode == .lanes)
        #expect(layout.collapsed.isEmpty, "wide Kanban never folds empty lanes")
        #expect(!layout.needsScroll)
        #expect(layout.columnWidth >= BoardLaneLayout.minColumnWidth)
    }

    @Test func mediumBoardFoldsEmptyLanesSoInboxStaysOnScreen() {
        // The split-view board from the audit: Backlog 3, Running 1, Inbox 2, nothing Done.
        let layout = BoardLaneLayout.plan(
            width: 575, counts: Self.counts(backlog: 3, running: 1, inbox: 2), selected: nil)
        #expect(layout.mode == .lanes)
        #expect(layout.collapsed == [.done])
        #expect(!layout.needsScroll, "Inbox must not scroll offscreen")
        #expect(layout.columnWidth >= BoardLaneLayout.compactColumnWidth)

        let emptyRunning = BoardLaneLayout.plan(
            width: 520, counts: Self.counts(backlog: 4, inbox: 2), selected: nil)
        #expect(emptyRunning.collapsed == [.running, .done])
        #expect(!emptyRunning.needsScroll)
    }

    @Test func mediumBoardStillShowsBacklogWhenEverythingIsEmpty() {
        let layout = BoardLaneLayout.plan(width: 560, counts: Self.counts(), selected: nil)
        #expect(layout.collapsed == [.running, .needsYou, .done])
    }

    @Test func mediumBoardScrollsWhenMeaningfulLanesStillDontFit() {
        let layout = BoardLaneLayout.plan(
            width: 480, counts: Self.counts(backlog: 1, running: 1, inbox: 1, done: 1), selected: nil)
        #expect(layout.mode == .lanes)
        #expect(layout.needsScroll)
        #expect(layout.columnWidth == BoardLaneLayout.scrollColumnWidth)
    }

    @Test func narrowBoardShowsOneFullLane() {
        let attention = BoardLaneLayout.plan(
            width: 335, counts: Self.counts(backlog: 4, inbox: 3), selected: nil)
        #expect(attention.mode == .single(.needsYou), "a narrow board opens on what needs you")
        #expect(attention.columnWidth == 335 - 2 * BoardLaneLayout.padding)

        let chosen = BoardLaneLayout.plan(
            width: 335, counts: Self.counts(backlog: 4, inbox: 3), selected: .backlog)
        #expect(chosen.mode == .single(.backlog))

        #expect(BoardLaneLayout.defaultLane(counts: Self.counts(backlog: 2, running: 1)) == .running)
        #expect(BoardLaneLayout.defaultLane(counts: Self.counts()) == .backlog)
    }

    @Test func laneAccessibilityLabelsCarryCounts() {
        #expect(BoardLaneLayout.accessibilityLabel(.needsYou, count: 0) == "Inbox, empty")
        #expect(BoardLaneLayout.accessibilityLabel(.running, count: 0, filtering: true)
            == "Running, no matching cards")
        #expect(BoardLaneLayout.accessibilityLabel(.done, count: 2, filtering: true) == "Done, 2 cards")
        #expect(BoardLaneLayout.accessibilityLabel(.backlog, count: 1) == "Backlog, 1 card")
        #expect(BoardLaneLayout.accessibilityLabel(.done, count: 5) == "Done, 5 cards")
    }

    @Test func taskSourcePrefersSessionTitleOverID() {
        #expect(TaskSourceLabel.text(sessionID: "bd52cf2f9a", title: "Fix percentage discounts")
            == "Fix percentage discounts")
        #expect(TaskSourceLabel.text(sessionID: "bd52cf2f9a", title: nil) == "bd52cf2f")
        #expect(TaskSourceLabel.text(sessionID: "bd52cf2f9a", title: "  New session ") == "bd52cf2f")
        #expect(TaskSourceLabel.text(sessionID: "bd52cf2f9a", title: "Untitled session") == "bd52cf2f")
        #expect(TaskSourceLabel.tooltip(sessionID: "bd52cf2f9a", title: "Fix discounts")
            == "session “Fix discounts” (bd52cf2f)")
        #expect(TaskSourceLabel.tooltip(sessionID: "bd52cf2f9a", title: "bd52cf2f") == "session bd52cf2f")
    }

    @Test func taskMarkdownEscapesPythonDunders() {
        let escape = TaskMarkdown.protectingIdentifiers
        #expect(escape("Raise ValueError in Order.__post_init__ when discount is negative.")
            == #"Raise ValueError in Order.\_\_post_init\_\_ when discount is negative."#)
        #expect(escape("Override __init__ and __repr__.") == #"Override \_\_init\_\_ and \_\_repr\_\_."#)
        #expect(escape("Edit pkg/__init__.py") == #"Edit pkg/\_\_init\_\_.py"#)
        #expect(escape("Call __enter__() first") == #"Call \_\_enter\_\_() first"#)
    }

    @Test func taskMarkdownKeepsDeliberateEmphasisAndCode() {
        let escape = TaskMarkdown.protectingIdentifiers
        #expect(escape("This is __Important__ and **bold**.") == "This is __Important__ and **bold**.")
        #expect(escape("Stay __Calm__.") == "Stay __Calm__.", "a full stop after emphasis is not an attribute")
        #expect(escape("Use `Order.__post_init__` here") == "Use `Order.__post_init__` here")
        #expect(escape("Mixed `__init__` and Order.__post_init__")
            == #"Mixed `__init__` and Order.\_\_post_init\_\_"#)
        let fenced = "```python\ndef __init__(self):\n    pass\n```\nThen __init__."
        #expect(escape(fenced) == "```python\ndef __init__(self):\n    pass\n```\nThen \\_\\_init\\_\\_.")
        #expect(escape("See https://example.com/__init__ for more") == "See https://example.com/__init__ for more")
        #expect(escape("Already Order.\\__post_init__") == "Already Order.\\__post_init__")
    }

    @Test func taskMarkdownRendersDundersLiterallyAndKeepsBold() {
        let snap = TypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let markdown = TaskMarkdown.protectingIdentifiers(
            "Raise ValueError in Order.__post_init__ when it is __Important__.")
        let rendered = TranscriptMarkdown.attributedString(forProse: markdown, typography: snap, theme: theme)
        let text = rendered.string as NSString
        #expect(rendered.string == "Raise ValueError in Order.__post_init__ when it is Important.")

        func font(at word: String) -> NSFont? {
            let range = text.range(of: word)
            guard range.location != NSNotFound else { return nil }
            return rendered.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
        }
        let plain = font(at: "Raise")
        #expect(plain != nil)
        #expect(font(at: "post_init") == plain, "a dunder renders as plain prose, not bold")
        #expect(font(at: "Important") != plain, "deliberate __emphasis__ stays bold")
    }

    @Test func failedLaunchingTaskMovesToInboxWithFailureReasonAndPaneID() throws {
        let now = Date()
        let paneID = UUID()
        let task = BoardTask(id: "fail0001", title: "Broken worktree task", done: false)
        let reason = "git worktree failed: fatal: invalid reference: main"
        let launchSession = BoardSessionSnapshot(
            sessionID: "", paneID: paneID, title: task.title, activity: .failed,
            failureReason: reason, isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )

        let columns = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [],
            launchingSessions: [task.id: launchSession]
        )

        #expect(columns[.backlog]?.isEmpty == true)
        #expect(columns[.running]?.isEmpty == true)
        let card = try #require(columns[.needsYou]?.first)
        #expect(columns[.needsYou]?.count == 1)
        #expect(card.task?.id == task.id)
        #expect(card.needsYouReason == .failed(reason))
        #expect(card.session?.paneID == paneID)
        #expect(card.sessionID == nil)
    }

    @Test func waitingLaunchingTaskMovesToInboxWithWaitingReason() throws {
        let now = Date()
        let paneID = UUID()
        let task = BoardTask(id: "wait0001", title: "Needs trust task", done: false)
        let launchSession = BoardSessionSnapshot(
            sessionID: "", paneID: paneID, title: task.title, activity: .waiting,
            failureReason: nil, isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )

        let columns = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [],
            launchingSessions: [task.id: launchSession]
        )

        #expect(columns[.backlog]?.isEmpty == true)
        #expect(columns[.running]?.isEmpty == true)
        let card = try #require(columns[.needsYou]?.first)
        #expect(card.task?.id == task.id)
        #expect(card.needsYouReason == .waiting)
        #expect(card.session?.paneID == paneID)
        #expect(card.sessionID == nil)
    }

    @Test func startingLaunchingTaskStaysInRunningWithPaneID() throws {
        let now = Date()
        let paneID = UUID()
        let task = BoardTask(id: "boot0001", title: "Booting task", done: false)
        let launchSession = BoardSessionSnapshot(
            sessionID: "", paneID: paneID, title: task.title, activity: .running,
            failureReason: nil, isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )

        let columns = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [],
            launchingSessions: [task.id: launchSession]
        )

        #expect(columns[.backlog]?.isEmpty == true)
        #expect(columns[.needsYou]?.isEmpty == true)
        let card = try #require(columns[.running]?.first)
        #expect(card.task?.id == task.id)
        #expect(card.needsYouReason == nil)
        #expect(card.session?.paneID == paneID)
        #expect(card.sessionID == nil)
    }

    @Test func launchingActivityMatrixReconcilesSidebarStatusAndComposerConnection() {
        func res(
            _ activity: SessionPane.Activity,
            underlyingFailure: Bool = false,
            acknowledged: Bool = false,
            reason: String? = nil
        ) -> SidebarStatus.Resolution {
            SidebarStatus.Resolution(
                activity: activity,
                hasUnderlyingFailure: underlyingFailure,
                isFailureAcknowledged: acknowledged,
                failureReason: reason
            )
        }

        // Direct sidebar states win regardless of composer connection.
        #expect(TaskBoard.launchingActivity(
            resolution: res(.failed, underlyingFailure: true, reason: "boom"),
            composerConnection: .failed("boom"),
            composerIsBusy: true
        ) == .failed)
        #expect(TaskBoard.launchingActivity(
            resolution: res(.waiting),
            composerConnection: .needsTrust(key: "k", code: ["setup.py"]),
            composerIsBusy: true
        ) == .waiting)
        #expect(TaskBoard.launchingActivity(
            resolution: res(.running),
            composerConnection: .attached,
            composerIsBusy: false
        ) == .running)

        // Dismissed error stays idle (Inbox) and never bounces back to Running.
        let dismissed = res(.idle, underlyingFailure: true, acknowledged: true, reason: "boom")
        #expect(TaskBoard.launchingActivity(
            resolution: dismissed, composerConnection: .failed("boom"), composerIsBusy: true
        ) == .idle)
        #expect(TaskBoard.launchingActivity(
            resolution: dismissed, composerConnection: .starting, composerIsBusy: true
        ) == .idle)
        #expect(TaskBoard.launchingActivity(
            resolution: dismissed, composerConnection: nil, composerIsBusy: false
        ) == .idle)

        // Clean idle sidebar status defers to the live composer connection (or terminal boot).
        let cleanIdle = res(.idle)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: .starting, composerIsBusy: false
        ) == .running)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: .reconnecting("Reconnecting…"), composerIsBusy: false
        ) == .running)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: .attached, composerIsBusy: true
        ) == .running)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: .attached, composerIsBusy: false
        ) == .idle)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: nil, composerIsBusy: false
        ) == .running)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: .needsTrust(key: "k", code: []), composerIsBusy: false
        ) == .idle)
        #expect(TaskBoard.launchingActivity(
            resolution: cleanIdle, composerConnection: .failed("boom"), composerIsBusy: false
        ) == .idle)
    }

    @Test func boundLaunchingSessionClaimsSessionIDAndPreventsDuplicateAdHocCard() throws {
        let now = Date()
        let paneID = UUID()
        // Task file on disk hasn't reloaded its `session_id` yet, while the pane already bound one.
        let task = BoardTask(id: "bind0001", title: "Freshly bound task", done: false)
        let boundSession = BoardSessionSnapshot(
            sessionID: "sess-bound", paneID: paneID, title: task.title, activity: .running,
            failureReason: nil, isUnread: false, isOpenPane: true, isHosted: true,
            worktreeName: "pcode-bind", planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )

        let columns = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [boundSession],
            launchingSessions: [task.id: boundSession]
        )

        let allCards = columns.values.flatMap { $0 }
        #expect(allCards.count == 1)
        let card = try #require(columns[.running]?.first)
        #expect(card.id == "task:\(task.id)")
        #expect(card.sessionID == "sess-bound")
        #expect(card.session?.paneID == paneID)
        #expect(columns[.needsYou]?.isEmpty == true)
    }

    @Test func closingFailedLaunchingPaneReturnsTaskToBacklog() throws {
        let now = Date()
        let paneID = UUID()
        let task = BoardTask(id: "rtry0001", title: "Retryable task", done: false)
        let failedLaunch = BoardSessionSnapshot(
            sessionID: "", paneID: paneID, title: task.title, activity: .failed,
            failureReason: "git worktree failed", isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )

        let whileFailed = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [],
            launchingSessions: [task.id: failedLaunch]
        )
        #expect(whileFailed[.needsYou]?.first?.task?.id == task.id)
        #expect(whileFailed[.backlog]?.isEmpty == true)

        // Closing the unbound pre-session pane drops it from `launchingSessions`; the task returns to Backlog.
        let afterClose = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [],
            launchingSessions: [:]
        )
        #expect(afterClose[.needsYou]?.isEmpty == true)
        #expect(afterClose[.running]?.isEmpty == true)
        let backlogCard = try #require(afterClose[.backlog]?.first)
        #expect(backlogCard.task?.id == task.id)
        #expect(backlogCard.session == nil)
        #expect(backlogCard.needsYouReason == nil)
    }

    @Test func doneTaskIgnoresUnboundLaunchSession() throws {
        let now = Date()
        let paneID = UUID()
        let task = BoardTask(id: "done0001", title: "Marked done after failure", done: true)
        let unboundFailed = BoardSessionSnapshot(
            sessionID: "", paneID: paneID, title: task.title, activity: .failed,
            failureReason: "git worktree failed", isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )

        let columns = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [],
            launchingSessions: [task.id: unboundFailed]
        )

        #expect(columns[.backlog]?.isEmpty == true)
        #expect(columns[.running]?.isEmpty == true)
        #expect(columns[.needsYou]?.isEmpty == true)
        let doneCard = try #require(columns[.done]?.first)
        #expect(doneCard.task?.id == task.id)
        #expect(doneCard.session == nil)
        #expect(doneCard.sessionID == nil)
        #expect(doneCard.needsYouReason == nil)

        // A bound launchSession (sessionID already assigned before tasks.json reloads) still
        // claims its sessionID so no duplicate ad-hoc card is emitted.
        let boundSession = BoardSessionSnapshot(
            sessionID: "sess-done-bound", paneID: paneID, title: task.title, activity: .idle,
            failureReason: nil, isUnread: false, isOpenPane: true, isHosted: true,
            worktreeName: "pcode-done", planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: now
        )
        let boundColumns = TaskBoard.buildColumns(
            tasks: [task],
            sessions: [boundSession],
            launchingSessions: [task.id: boundSession]
        )
        #expect(boundColumns.values.flatMap { $0 }.count == 1)
        #expect(boundColumns[.done]?.first?.sessionID == "sess-done-bound")
    }

    @Test func canRetryRejectsDoneCardsAndRequiresFailedConnection() {
        let paneID = UUID()
        let activeTask = BoardTask(id: "actv0001", title: "Active failed task", done: false)
        let doneTask = BoardTask(id: "done0002", title: "Done task", done: true)
        let failedSnap = BoardSessionSnapshot(
            sessionID: "", paneID: paneID, title: activeTask.title, activity: .failed,
            failureReason: "boom", isUnread: false, isOpenPane: true, isHosted: false,
            worktreeName: nil, planCompleted: 0, planTotal: 0, planHeadline: nil, updatedDate: Date()
        )

        let inboxCard = BoardCard(
            id: "task:\(activeTask.id)", task: activeTask, session: failedSnap, column: .needsYou,
            title: activeTask.title, blockerIDs: [], blockerTitles: [],
            needsYouReason: .failed("boom"), worktreeName: nil, planLabel: nil,
            planHeadline: nil, updatedDate: Date()
        )
        #expect(TaskBoard.canRetry(inboxCard, connection: .failed("boom")))
        #expect(!TaskBoard.canRetry(inboxCard, connection: .starting))
        #expect(!TaskBoard.canRetry(inboxCard, connection: .attached))
        #expect(!TaskBoard.canRetry(inboxCard, connection: .reconnecting("Reconnecting…")))
        #expect(!TaskBoard.canRetry(inboxCard, connection: .needsTrust(key: "k", code: [])))
        #expect(!TaskBoard.canRetry(inboxCard, connection: nil))

        let doneColumnCard = BoardCard(
            id: "task:\(doneTask.id)", task: doneTask, session: failedSnap, column: .done,
            title: doneTask.title, blockerIDs: [], blockerTitles: [],
            needsYouReason: nil, worktreeName: nil, planLabel: nil,
            planHeadline: nil, updatedDate: Date()
        )
        #expect(!TaskBoard.canRetry(doneColumnCard, connection: .failed("boom")))

        // Ad-hoc Done session card also disallows Retry even if its pane connection failed.
        let doneSessionCard = BoardCard(
            id: "session:sess-1", task: nil, session: failedSnap, column: .done,
            title: "Finished session", blockerIDs: [], blockerTitles: [],
            needsYouReason: nil, worktreeName: nil, planLabel: nil,
            planHeadline: nil, updatedDate: Date()
        )
        #expect(!TaskBoard.canRetry(doneSessionCard, connection: .failed("boom")))

        // Defensive: a card whose task is marked done disallows Retry regardless of column.
        let mismatchedDoneTaskCard = BoardCard(
            id: "task:\(doneTask.id)", task: doneTask, session: failedSnap, column: .needsYou,
            title: doneTask.title, blockerIDs: [], blockerTitles: [],
            needsYouReason: .failed("boom"), worktreeName: nil, planLabel: nil,
            planHeadline: nil, updatedDate: Date()
        )
        #expect(!TaskBoard.canRetry(mismatchedDoneTaskCard, connection: .failed("boom")))
    }

    @Test @MainActor
    func quickAddCannotReintroduceAnExcludedDefaultProject() {
        let home = NSHomeDirectory()
        func paths(_ initial: String, groups: [String]) -> [String] {
            QuickAddTaskOverlay.projectChoices(
                initial: initial, scopedPaths: groups, includesProject: { $0 != home }
            ).map(\.path)
        }
        #expect(paths(home, groups: []).isEmpty)
        #expect(paths(home, groups: ["/project"]) == ["/project"])
        #expect(paths("/new", groups: ["/project"]) == ["/new", "/project"])
        #expect(paths("/project", groups: ["/project/"]) == ["/project"])
    }

    @Test @MainActor
    func quickAddFooterDoesNotTruncateDefaultModelPill() {
        final class Recorder {
            var pillWidth: CGFloat = 0
            var footerSize: CGSize = .zero
        }

        func idealPillWidth(model: String) -> CGFloat {
            let pill = TaskModelPill(
                model: .constant(model),
                projectPath: "/tmp/pcode-quick-add-test",
                showsProvider: false,
                loadDefaultModel: { "" }
            )
            return NSHostingController(rootView: pill)
                .sizeThatFits(in: CGSize(width: 1000, height: 100)).width
        }

        func measureFooter(model: String, showNotes: Bool = false) -> (pillWidth: CGFloat, footerWidth: CGFloat, footerHeight: CGFloat) {
            let recorder = Recorder()
            let view = QuickAddTaskFooter(
                showNotes: .constant(showNotes),
                model: .constant(model),
                projectPath: "/tmp/pcode-quick-add-test",
                canSubmit: true,
                loadDefaultModel: { "" },
                onPillWidthChange: { recorder.pillWidth = $0 },
                onToggleNotes: {},
                onSubmit: {}
            )
            .onGeometryChange(for: CGSize.self) { $0.size } action: { recorder.footerSize = $0 }
            .padding(16)
            .frame(width: 480)

            let controller = NSHostingController(rootView: view)
            let size = controller.sizeThatFits(in: CGSize(width: 480, height: 200))
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: max(size.height, 60)),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = controller.view
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return (recorder.pillWidth, recorder.footerSize.width, recorder.footerSize.height)
        }

        let idealDefault = idealPillWidth(model: "")
        #expect(idealDefault > 150, "Default model pill naturally exceeds the old 150pt clamp")
        for showNotes in [false, true] {
            let defaultFooter = measureFooter(model: "", showNotes: showNotes)
            #expect(
                defaultFooter.pillWidth >= idealDefault - 0.5,
                "Default model pill should not truncate (showNotes=\(showNotes)): got \(defaultFooter.pillWidth), ideal \(idealDefault)"
            )
            #expect(defaultFooter.footerWidth <= 448.5)
            #expect(defaultFooter.footerHeight > 0 && defaultFooter.footerHeight < 36)
        }

        let shortModel = "o3"
        let idealShort = idealPillWidth(model: shortModel)
        let shortFooter = measureFooter(model: shortModel)
        #expect(shortFooter.pillWidth >= idealShort - 0.5 && shortFooter.pillWidth <= idealShort + 1)
        #expect(shortFooter.footerWidth <= 448.5)
        #expect(shortFooter.footerHeight > 0 && shortFooter.footerHeight < 36)

        let sixtyCharModel = "claude-opus-4-6-experimental-snapshot-identifier-20261217-01"
        #expect(sixtyCharModel.count == 60)
        let idealSixty = idealPillWidth(model: sixtyCharModel)
        let sixtyFooter = measureFooter(model: sixtyCharModel)
        #expect(sixtyFooter.pillWidth > 150, "Long model pill should use available row width beyond 150pt")
        #expect(sixtyFooter.pillWidth < idealSixty - 1, "60-char model pill should still truncate inside 480pt")
        #expect(sixtyFooter.footerWidth <= 448, "Footer must not overflow the 448pt content width (got \(sixtyFooter.footerWidth))")
        #expect(sixtyFooter.footerHeight > 0 && sixtyFooter.footerHeight < 36)
    }

    @Test func taskDetailSheetGuardsUnsavedEditsAndCloseTooltip() {
        // Clean read mode: Esc closes and the tooltip says so.
        #expect(TaskDetailSheetGuard.closeShortcutEnabled(isEditing: false, hasUnsavedChanges: false))
        #expect(TaskDetailSheetGuard.closeHelp(isEditing: false, hasUnsavedChanges: false) == "Close (Esc)")
        #expect(TaskDetailSheetGuard.closeAction(hasUnsavedChanges: false) == .dismiss)

        // Dirty read or edit mode: Esc is suppressed, tooltip drops "(Esc)", and Close confirms discard.
        for editing in [false, true] {
            #expect(!TaskDetailSheetGuard.closeShortcutEnabled(isEditing: editing, hasUnsavedChanges: true))
            #expect(TaskDetailSheetGuard.closeHelp(isEditing: editing, hasUnsavedChanges: true) == "Close")
            #expect(TaskDetailSheetGuard.closeAction(hasUnsavedChanges: true) == .confirmDiscard)
        }

        // Clean edit mode: Esc belongs to Cancel (preview), not Close, and closing needs no confirmation.
        #expect(!TaskDetailSheetGuard.closeShortcutEnabled(isEditing: true, hasUnsavedChanges: false))
        #expect(TaskDetailSheetGuard.closeHelp(isEditing: true, hasUnsavedChanges: false) == "Close")
        #expect(TaskDetailSheetGuard.closeAction(hasUnsavedChanges: false) == .dismiss)

        // Dirty detection checks title (trimmed), body, model, effort, done, and blockers.
        var saved = BoardTask(
            id: "edit0001", title: "Ship fix", body: "Original notes", done: false,
            blockedBy: ["blk1"]
        )
        saved.model = "anthropic:claude-sonnet"
        saved.effort = "medium"
        #expect(!TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "  Ship fix  ", body: "Original notes",
            model: "anthropic:claude-sonnet", effort: "medium", done: false, blockedBy: ["blk1"]))
        #expect(TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "Ship fix v2", body: "Original notes",
            model: "anthropic:claude-sonnet", effort: "medium", done: false, blockedBy: ["blk1"]))
        #expect(TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "Ship fix", body: "Edited notes",
            model: "anthropic:claude-sonnet", effort: "medium", done: false, blockedBy: ["blk1"]))
        #expect(TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "Ship fix", body: "Original notes",
            model: "", effort: "medium", done: false, blockedBy: ["blk1"]))
        #expect(TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "Ship fix", body: "Original notes",
            model: "anthropic:claude-sonnet", effort: "high", done: false, blockedBy: ["blk1"]))
        #expect(TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "Ship fix", body: "Original notes",
            model: "anthropic:claude-sonnet", effort: "medium", done: true, blockedBy: ["blk1"]))
        #expect(TaskDetailSheetGuard.hasUnsavedChanges(
            saved: saved, title: "Ship fix", body: "Original notes",
            model: "anthropic:claude-sonnet", effort: "medium", done: false, blockedBy: []))
    }

    @Test func boardDropValidationRejectsInboxLane() {
        #expect(BoardLaneDropTarget.acceptsDrop(on: .backlog))
        #expect(BoardLaneDropTarget.acceptsDrop(on: .running))
        #expect(BoardLaneDropTarget.acceptsDrop(on: .done))
        #expect(!BoardLaneDropTarget.acceptsDrop(on: .needsYou))
    }
}
