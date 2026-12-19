import AppKit
import Foundation
import Testing
@testable import Ghostty

/// Verifies `PCodeScheduleStore` reads what `pcode.schedules` writes (the shared
/// `tests/data/schedule_cases.json` fixtures), plus the pieces that are the app's own:
/// claim liveness, the sheet's rule round trips, row labels and the ticker's decisions.
@Suite
struct PCodeScheduleStoreTests {
    struct Expected: Decodable, Sendable {
        let id: String
        let title: String
        let prompt: String
        let rule: String
        let timezone: String
        let enabled: Bool
        let model: String
        let effort: String
        let worktree: Bool
        let sandbox: Bool
        let max_minutes: Int
        let session_id: String
        let next_run: String
        let last_run: String
        let last_status: String
        let last_error: String
        let last_session_id: String
        let runs: [String]
        let run_count: Int
        let max_runs: Int
        let expires_at: String
        let created_by: String
    }

    struct ParseCase: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let fallback_id: String
        let markdown: String
        let expected: Expected
        var testDescription: String { name }
    }

    struct InvalidCase: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let markdown: String
        var testDescription: String { name }
    }

    struct Fixture: Decodable {
        let parse_cases: [ParseCase]
        let invalid_cases: [InvalidCase]
    }

    private final class Anchor {}

    static let fixture: Fixture = {
        guard let url = Bundle(for: Anchor.self).url(forResource: "schedule_cases", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let fixture = try? JSONDecoder().decode(Fixture.self, from: data)
        else {
            return Fixture(parse_cases: [], invalid_cases: [])
        }
        return fixture
    }()

    static func date(_ stamp: String) -> Date {
        PCodeScheduleStore.parseStamp(stamp)!
    }

    static let utc = TimeZone(identifier: "UTC")!
    static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar
    }

    // MARK: The shared fixture

    @Test func theFixtureLoads() {
        #expect(!Self.fixture.parse_cases.isEmpty)
        #expect(!Self.fixture.invalid_cases.isEmpty)
    }

    @Test(arguments: fixture.parse_cases)
    func parseMatchesPython(_ testCase: ParseCase) throws {
        let parsed = try PCodeScheduleStore.parse(testCase.markdown, fallbackID: testCase.fallback_id)
        let expected = testCase.expected
        #expect(parsed.id == expected.id)
        #expect(parsed.title == expected.title)
        #expect(parsed.prompt == expected.prompt)
        #expect(parsed.rule == expected.rule)
        #expect(parsed.timezone == expected.timezone)
        #expect(parsed.enabled == expected.enabled)
        #expect(parsed.model == expected.model)
        #expect(parsed.effort == expected.effort)
        #expect(parsed.worktree == expected.worktree)
        #expect(parsed.sandbox == expected.sandbox)
        #expect(parsed.maxMinutes == expected.max_minutes)
        #expect(parsed.sessionID == expected.session_id)
        #expect(parsed.nextRun == expected.next_run)
        #expect(parsed.lastRun == expected.last_run)
        #expect(parsed.lastStatus == expected.last_status)
        #expect(parsed.lastError == expected.last_error)
        #expect(parsed.lastSessionID == expected.last_session_id)
        #expect(parsed.runs == expected.runs)
        #expect(parsed.runCount == expected.run_count)
        #expect(parsed.maxRuns == expected.max_runs)
        #expect(parsed.expiresAt == expected.expires_at)
        #expect(parsed.createdBy == expected.created_by)
        // Every stored rule in the fixture is one the sheet can show and write back unchanged.
        #expect(PCodeScheduleRule(text: parsed.rule)?.text == parsed.rule)
    }

    @Test(arguments: fixture.invalid_cases)
    func invalidFilesThrow(_ testCase: InvalidCase) {
        #expect(throws: Error.self) {
            _ = try PCodeScheduleStore.parse(testCase.markdown)
        }
    }

    // MARK: Listing and claims

    private func withStore(_ body: (_ project: String, _ root: URL, _ directory: URL) throws -> Void) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-schedule-tests-\(UUID().uuidString)")
        let project = tmp.appendingPathComponent("repo")
        let root = tmp.appendingPathComponent("schedules")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let directory = PCodeScheduleStore.projectDirectory(for: project.path, root: root)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(".claims"), withIntermediateDirectories: true)
        try body(project.path, root, directory)
    }

    private func write(_ id: String, _ lines: [String], prompt: String = "Do it.", in directory: URL) throws {
        let text = (["---", "id: \(id)", "title: \(id) title"] + lines + ["---", "", prompt, ""]).joined(separator: "\n")
        try text.write(to: directory.appendingPathComponent("\(id).md"), atomically: true, encoding: .utf8)
    }

    @Test func theDirectoryIsKeyedLikeTasks() throws {
        try withStore { project, root, directory in
            let key = PCodeTaskStore.projectKey(for: PCodeTaskStore.resolveMainCheckout(for: project))
            #expect(directory.path == root.appendingPathComponent(key).path)
            #expect(directory.lastPathComponent
                == PCodeTaskStore.projectDirectory(for: project, root: root).lastPathComponent)
        }
    }

    @Test func rootFollowsTheEnvironment() {
        #expect(PCodeScheduleStore.schedulesRoot(environment: ["PCODE_SCHEDULE_DIR": "/tmp/s"]).path == "/tmp/s")
        #expect(PCodeScheduleStore.schedulesRoot(environment: ["XDG_STATE_HOME": "/tmp/state"]).path
            == "/tmp/state/pcode/schedules")
        #expect(PCodeScheduleStore.schedulesRoot(environment: [:]).path.hasSuffix("/.local/state/pcode/schedules"))
    }

    @Test func listReadsSchedulesOldestFirstAndSkipsEverythingElse() throws {
        try withStore { project, root, directory in
            try write("bbbb", ["rule: every 2h", "created_at: 2026-12-02T00:00:00Z"], in: directory)
            try write("aaaa", ["rule: daily 09:00", "created_at: 2026-12-03T00:00:00Z"], in: directory)
            try "not a schedule".write(to: directory.appendingPathComponent("broken.md"), atomically: true, encoding: .utf8)
            try "/some/project\n".write(to: directory.appendingPathComponent(".project"), atomically: true, encoding: .utf8)
            try "log".write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

            let listed = PCodeScheduleStore.list(projectPath: project, root: root)
            #expect(listed.map(\.id) == ["bbbb", "aaaa"])
            #expect(listed[0].prompt == "Do it.")
            #expect(PCodeScheduleStore.list(projectPath: project + "-missing", root: root).isEmpty)
            #expect(PCodeScheduleStore.knownProjects(root: root) == ["/some/project"])
        }
    }

    @Test func aClaimIsLiveOnlyWhileItsProcessIs() throws {
        try withStore { _, _, directory in
            let claim = directory.appendingPathComponent(".claims/aaaa.json")
            #expect(!PCodeScheduleStore.isClaimed(id: "aaaa", directory: directory))

            try "{\"pid\": \(getpid()), \"created\": 1.0}".write(to: claim, atomically: true, encoding: .utf8)
            #expect(PCodeScheduleStore.isClaimed(id: "aaaa", directory: directory))

            // A PID far past any the system hands out: its holder is gone.
            try "{\"pid\": 2147483000}".write(to: claim, atomically: true, encoding: .utf8)
            #expect(!PCodeScheduleStore.isClaimed(id: "aaaa", directory: directory))

            // Unlike a task's, a claim that cannot be read is not held.
            try "".write(to: claim, atomically: true, encoding: .utf8)
            #expect(!PCodeScheduleStore.isClaimed(id: "aaaa", directory: directory))
            #expect(!PCodeScheduleStore.isClaimed(id: "../aaaa", directory: directory))
        }
    }

    @Test func aRunningScheduleWithoutALiveClaimReadsAsInterrupted() throws {
        try withStore { project, root, directory in
            try write("live", ["rule: every 1h", "last_status: running"], in: directory)
            try write("dead", ["rule: every 1h", "last_status: running"], in: directory)
            try "{\"pid\": \(getpid())}".write(
                to: directory.appendingPathComponent(".claims/live.json"), atomically: true, encoding: .utf8)

            let listed = Dictionary(
                uniqueKeysWithValues: PCodeScheduleStore.list(projectPath: project, root: root).map { ($0.id, $0) })
            #expect(listed["live"]?.runState == .running)
            #expect(listed["dead"]?.runState == .problem("The run was interrupted before it finished."))
        }
    }

    @Test func runStateCarriesTheErrorAsItsDetail() {
        var schedule = PCodeSchedule(id: "a", title: "A")
        #expect(schedule.runState == .none)
        schedule.lastStatus = "completed"
        #expect(schedule.runState == .completed)
        schedule.lastStatus = "failed"
        schedule.lastError = "The turn failed; see the session."
        #expect(schedule.runState == .problem("The turn failed; see the session."))
        #expect(PCodeScheduleStore.detail(schedule, zone: Self.utc).contains("The turn failed; see the session."))
        schedule.lastStatus = "timeout"
        schedule.lastError = ""
        #expect(schedule.runState == .problem("The run took longer than its time limit and was stopped."))
        for quiet in ["cancelled", "skipped", "expired", ""] {
            schedule.lastStatus = quiet
            #expect(schedule.runState == .none)
        }
    }

    @Test func checkInsNeitherBadgeTheSessionNorClaimToStopItsTurn() {
        var schedule = PCodeSchedule(
            id: "wake-abc", title: "Check in", sessionID: "target", lastStatus: "timeout", runs: ["past"])
        #expect(schedule.isWorkWake)
        #expect(schedule.badgeSessionIDs.isEmpty)
        #expect(schedule.runState == .problem("Stopped waiting for the check-in; see the session."))
        #expect(PCodeScheduleStore.detail(schedule).contains("open the check-in session"))
        schedule.id = "ordinary-wake-abc"
        #expect(!schedule.isWorkWake)
        #expect(schedule.badgeSessionIDs == ["past", "target"])
    }

    @Test @MainActor func openingCheckInNeverEditsOrFallsBackToPrefixOrLastRun() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = PCodeWorkspace(ghostty: ghostty)
        let root = PCodeWorkspace.normalizePath("/tmp/schedule-\(UUID())")
        let id = UUID().uuidString.lowercased()
        let session = PCodeComposerSession(
            directory: root, resumeSessionID: nil, launchHostID: "cafe0000", existingHostID: "cafe0000")
        let pane = PCodeSessionPane(composer: session, directory: root, projectPath: root, sessionID: id)
        defer {
            workspace.browserRegistry.stop()
            pane.browserStore.teardown()
            session.stop()
        }
        workspace.resources.panes = [pane]
        let timer = PCodeSchedule(
            id: "wake-abc", title: "Check in", prompt: "review", sessionID: String(id.prefix(12)), lastSessionID: id)
        let target = try #require(PCodeTranscriptEventTarget.schedule("review", sessionID: id, in: [timer]))
        workspace.presentSchedule(target, projectPath: root)
        #expect(workspace.editingSchedule == nil)
        #expect(workspace.selected != pane.id)
        workspace.resources.restarting = true  // Don't persist the test selection.
        var exact = timer
        exact.sessionID = id
        workspace.presentSchedule(exact, projectPath: root)
        #expect(workspace.selected == pane.id)
        #expect(workspace.editingSchedule == nil)
        var ordinary = timer
        ordinary.id = "abc"
        workspace.presentSchedule(ordinary, projectPath: root)
        #expect(workspace.editingSchedule?.schedule == ordinary)
    }

    // MARK: Rules

    @Test(arguments: [
        "every 30m", "every 2h", "every 1d", "every 90m",
        "daily 09:00", "daily 23:59", "daily 00:05",
        "weekly mon 09:00", "weekly mon,wed,fri 08:30", "weekly sat,sun 18:00",
        "once 2026-12-07T09:00", "once 2027-01-31T00:00",
    ])
    func canonicalRulesRoundTrip(_ text: String) {
        #expect(PCodeScheduleRule(text: text)?.text == text)
    }

    @Test(arguments: [
        "", "hourly", "every", "every 2", "every 0h", "every 2w", "every -5m", "daily", "daily 9", "daily 24:00",
        "daily 09:60", "weekly 09:00", "weekly mon,xyz 09:00", "weekly , 09:00", "once 2026-12-07",
        "once 2026-13-07T09:00", "once tomorrow", "in 20m",
    ])
    func otherRulesAreNotRead(_ text: String) {
        #expect(PCodeScheduleRule(text: text) == nil)
    }

    @Test func rulesComposeFromTheControls() {
        var rule = PCodeScheduleRule()
        rule.kind = .every
        rule.count = 45
        rule.unit = .minutes
        #expect(rule.text == "every 45m")
        #expect(rule.summary == "Every 45 minutes")
        rule.count = 1
        rule.unit = .days
        #expect(rule.summary == "Every day")

        rule.kind = .weekly
        rule.days = [4, 0, 2]
        rule.hour = 8
        rule.minute = 5
        #expect(rule.text == "weekly mon,wed,fri 08:05")
        #expect(rule.summary == "Weekly on Mon, Wed, Fri at 08:05")
        #expect(rule.problem == nil)
        rule.days = []
        #expect(rule.problem == "Choose at least one day.")

        rule.kind = .daily
        #expect(rule.text == "daily 08:05")
        #expect(rule.problem == nil)
    }

    @Test func aOneShotKeepsItsWallClockThroughThePicker() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let stored = PCodeScheduleRule(text: "once 2026-12-07T09:30")!
        // The picker shows the numbers in the user's calendar, whatever zone the rule is in.
        let shown = stored.wallClock(calendar: calendar)
        #expect(calendar.dateComponents([.day, .hour, .minute], from: shown) == DateComponents(day: 7, hour: 9, minute: 30))

        var edited = stored
        edited.setWallClock(shown.addingTimeInterval(86_400 + 15 * 60), calendar: calendar)
        #expect(edited.text == "once 2026-12-08T09:45")
    }

    // MARK: The sheet's draft and commands

    @Test func aNewDraftStartsAtTheNextFullHour() {
        let draft = PCodeScheduleDraft(now: Self.date("2026-12-06T21:40:00Z"), calendar: Self.utcCalendar)
        #expect(draft.rule.kind == .daily)
        #expect(draft.rule.text == "daily 22:00")
        var once = draft.rule
        once.kind = .once
        #expect(once.text == "once 2026-12-06T22:00")
        // 2026-12-06 is a Sunday.
        var weekly = draft.rule
        weekly.kind = .weekly
        #expect(weekly.text == "weekly sun 22:00")
        #expect(draft.worktree && !draft.sandbox && draft.maxMinutes == 60 && draft.expires == nil)
        #expect(draft.problem == "Write the prompt to send.")
    }

    @Test func addingSendsOnlyWhatIsNotTheDefault() {
        var draft = PCodeScheduleDraft(now: Self.date("2026-12-06T21:40:00Z"), calendar: Self.utcCalendar)
        draft.prompt = "  Check CI.\n"
        #expect(PCodeScheduleStore.saveArguments(draft, editing: nil, projectPath: "/repo") == [
            "schedules", "add", "--rule=daily 22:00", "--prompt=Check CI.", "--json", "-C", "/repo",
        ])

        draft.title = "-v is a title"
        draft.model = "claude:claude-sonnet-5-5"
        draft.effort = "high"
        draft.worktree = false
        draft.sandbox = true
        draft.maxMinutes = 0
        draft.expires = "2027-01-01"
        #expect(PCodeScheduleStore.saveArguments(draft, editing: nil, projectPath: "/repo") == [
            "schedules", "add", "--rule=daily 22:00", "--prompt=Check CI.", "--model=claude:claude-sonnet-5-5",
            "--effort=high", "--no-worktree", "--sandbox", "--max-minutes=0", "--expires=2027-01-01",
            "--json", "-C", "/repo", "--", "-v is a title",
        ])
    }

    @Test func aSessionScheduleSendsTheSessionAndNoModelOrWorktree() {
        var draft = PCodeScheduleDraft(
            sessionID: "3f9c2a10", now: Self.date("2026-12-06T21:40:00Z"), calendar: Self.utcCalendar)
        draft.prompt = "Status?"
        draft.model = "ignored"
        draft.effort = "xhigh"
        draft.worktree = false
        #expect(PCodeScheduleStore.saveArguments(draft, editing: nil, projectPath: "/repo") == [
            "schedules", "add", "--rule=daily 22:00", "--prompt=Status?", "--session=3f9c2a10", "--json", "-C", "/repo",
        ])
    }

    @Test func editingSendsOnlyWhatChanged() throws {
        let schedule = try PCodeScheduleStore.parse(Self.fixture.parse_cases[1].markdown)
        #expect(schedule.sessionID == "3f9c2a10")
        let initial = PCodeScheduleDraft(schedule, now: Self.date("2026-12-06T21:40:00Z"), calendar: Self.utcCalendar)
        #expect(initial.rule.text == schedule.rule)
        #expect(initial.title == "Triage red CI" && initial.sandbox && initial.maxMinutes == 0)
        // 22:59 UTC on Jan 1 is still Jan 1 in Berlin, the schedule's zone.
        #expect(initial.expires == "2027-01-01")

        // Untouched: nothing but the ID, so an unchanged rule is never re-timed.
        #expect(PCodeScheduleStore.saveArguments(initial, editing: (schedule, initial), projectPath: "/repo") == [
            "schedules", "update", "nightly-ci", "--json", "-C", "/repo",
        ])

        var draft = initial
        draft.title = "Triage CI"
        draft.prompt = "New prompt"
        draft.rule.days = [1]
        draft.sandbox = false
        draft.maxMinutes = 30
        draft.expires = nil
        // A schedule that sends to a session has no model, effort or worktree to change.
        draft.model = "other"
        draft.effort = "low"
        draft.worktree = true
        #expect(PCodeScheduleStore.saveArguments(draft, editing: (schedule, initial), projectPath: "/repo") == [
            "schedules", "update", "nightly-ci", "--title=Triage CI", "--rule=weekly tue 08:30", "--prompt=New prompt",
            "--no-sandbox", "--max-minutes=30", "--expires=", "--json", "-C", "/repo",
        ])
    }

    @Test func aRuleTheControlsCannotShowIsLeftAloneUnlessChanged() {
        var schedule = PCodeSchedule(id: "odd", title: "Odd", prompt: "x", rule: "fortnightly")
        schedule.model = "m"
        let initial = PCodeScheduleDraft(schedule, now: Self.date("2026-12-06T21:40:00Z"), calendar: Self.utcCalendar)
        var draft = initial
        draft.model = ""
        draft.worktree = false
        #expect(PCodeScheduleStore.saveArguments(draft, editing: (schedule, initial), projectPath: "/repo") == [
            "schedules", "update", "odd", "--model=", "--no-worktree", "--json", "-C", "/repo",
        ])
    }

    @Test func aFailedCommandGivesItsReason() {
        #expect(PCodeScheduleStore.failureReason(
            "Welcome to the shell\npcode schedules: The shortest interval is 5 minutes: every run is its own session.\n")
            == "The shortest interval is 5 minutes: every run is its own session.")
        #expect(PCodeScheduleStore.failureReason("pcode: command not found\n") == "pcode: command not found")
        #expect(PCodeScheduleStore.failureReason("") == "pcode schedules failed.")
    }

    // MARK: Next-run labels

    @Test func nextRunLabelsAreShortAndRelativeThenAbsolute() {
        let now = Self.date("2026-12-06T21:00:00Z")  // A Sunday.
        var schedule = PCodeSchedule(id: "a", title: "A", rule: "daily 09:00")
        func label(_ next: String) -> String {
            schedule.nextRun = next
            return PCodeScheduleStore.nextRunLabel(schedule, now: now, zone: Self.utc)
        }
        #expect(label("2026-12-06T20:59:00Z") == "due")
        #expect(label("2026-12-06T21:00:00Z") == "due")
        #expect(label("2026-12-06T21:00:20Z") == "in 1 m")
        #expect(label("2026-12-06T21:20:00Z") == "in 20 m")
        #expect(label("2026-12-06T21:59:30Z") == "in 1 h")
        #expect(label("2026-12-07T00:10:00Z") == "in 3 h")
        #expect(label("2026-12-07T08:59:00Z") == "in 11 h")
        #expect(label("2026-12-07T09:00:00Z") == "Mon 09:00")
        #expect(label("2026-12-11T18:30:00Z") == "Fri 18:30")
        #expect(label("2026-12-14T09:00:00Z") == "Dec 14")
        #expect(label("") == "")
        // The clock time is the reader's, not UTC.
        schedule.nextRun = "2026-12-07T14:00:00Z"
        #expect(PCodeScheduleStore.nextRunLabel(schedule, now: now, zone: TimeZone(identifier: "America/New_York")!)
            == "Mon 09:00")
    }

    @Test func aDisabledScheduleIsPausedOrEnded() {
        let now = Self.date("2026-12-06T21:00:00Z")
        var schedule = PCodeSchedule(id: "a", title: "A", rule: "daily 09:00", enabled: false)
        #expect(PCodeScheduleStore.nextRunLabel(schedule, now: now) == "Paused")
        #expect(!schedule.hasEnded)

        schedule.rule = "once 2026-12-01T09:00"
        #expect(PCodeScheduleStore.nextRunLabel(schedule, now: now) == "Paused")
        schedule.runCount = 1
        #expect(PCodeScheduleStore.nextRunLabel(schedule, now: now) == "Ended")

        schedule = PCodeSchedule(id: "a", title: "A", rule: "every 1h", enabled: false, runCount: 3, maxRuns: 3)
        #expect(schedule.hasEnded)
        schedule = PCodeSchedule(id: "a", title: "A", rule: "every 1h", enabled: false, lastStatus: "expired")
        #expect(schedule.hasEnded)
        schedule.enabled = true
        #expect(!schedule.hasEnded)
    }

    // MARK: The ticker's decisions

    private func schedule(_ id: String, next: String, enabled: Bool = true) -> PCodeSchedule {
        PCodeSchedule(id: id, title: id, rule: "every 1h", enabled: enabled, nextRun: next)
    }

    @Test func nothingEnabledMeansNothingToDo() {
        let now = Self.date("2026-12-06T21:00:00Z")
        let plan = PCodeScheduleTickPlan.make(
            schedules: ["/a": [schedule("x", next: "2026-12-06T20:00:00Z", enabled: false)], "/b": []],
            state: .init(), now: now)
        #expect(plan == PCodeScheduleTickPlan())
    }

    @Test func dueProjectsRunAndTheEarliestFutureRunIsTheNextWake() {
        let now = Self.date("2026-12-06T21:00:00Z")
        let plan = PCodeScheduleTickPlan.make(
            schedules: [
                "/due": [schedule("x", next: "2026-12-06T21:00:00Z"), schedule("y", next: "2026-12-06T23:00:00Z")],
                "/later": [schedule("z", next: "2026-12-06T21:30:00Z")],
                "/paused": [schedule("p", next: "2026-12-06T20:00:00Z", enabled: false)],
            ],
            state: .init(), now: now)
        #expect(plan.projects == ["/due"])
        #expect(plan.nextWake == Self.date("2026-12-06T21:30:00Z"))
        #expect(plan.anyEnabled)
        #expect(plan.attempts == [
            PCodeScheduleTickPlan.attemptKey(store: "/due", schedule: "x"): .init(due: "2026-12-06T21:00:00Z", at: now),
        ])
    }

    @Test func aScheduleStillDueAtTheSameTimeWaitsBeforeItIsTickedAgain() {
        let start = Self.date("2026-12-06T21:00:00Z")
        let schedules = ["/a": [schedule("x", next: "2026-12-06T21:00:00Z")]]
        var state = PCodeScheduleTickState()

        var plan = PCodeScheduleTickPlan.make(schedules: schedules, state: state, now: start)
        #expect(plan.projects == ["/a"])
        state.attempts = plan.attempts
        state.inFlight = ["/a"]

        // `run-due` is still going: never a second one.
        plan = PCodeScheduleTickPlan.make(schedules: schedules, state: state, now: start.addingTimeInterval(1))
        #expect(plan.projects.isEmpty)
        state.attempts = plan.attempts
        state.inFlight = []

        // It returned, but its follower has not moved `next_run` on yet: no hot loop.
        plan = PCodeScheduleTickPlan.make(schedules: schedules, state: state, now: start.addingTimeInterval(2))
        #expect(plan.projects.isEmpty)
        #expect(plan.nextWake == start.addingTimeInterval(60))
        #expect(plan.attempts == state.attempts)

        // Still due a minute on: the follower never got going, so try again.
        plan = PCodeScheduleTickPlan.make(schedules: schedules, state: state, now: start.addingTimeInterval(60))
        #expect(plan.projects == ["/a"])
        #expect(plan.attempts.values.map(\.at) == [start.addingTimeInterval(60)])
    }

    @Test func aNewDueTimeIsTickedAtOnce() {
        let start = Self.date("2026-12-06T21:00:00Z")
        let key = PCodeScheduleTickPlan.attemptKey(store: "/a", schedule: "x")
        let state = PCodeScheduleTickState(attempts: [key: .init(due: "2026-12-06T21:00:00Z", at: start)])

        // The follower moved it on, to a time that is itself already due.
        var plan = PCodeScheduleTickPlan.make(
            schedules: ["/a": [schedule("x", next: "2026-12-06T21:00:05Z")]],
            state: state, now: start.addingTimeInterval(10))
        #expect(plan.projects == ["/a"])

        // Moved on into the future: the old attempt is forgotten.
        plan = PCodeScheduleTickPlan.make(
            schedules: ["/a": [schedule("x", next: "2026-12-06T22:00:00Z")]],
            state: state, now: start.addingTimeInterval(10))
        #expect(plan.projects.isEmpty)
        #expect(plan.attempts.isEmpty)
        #expect(plan.nextWake == Self.date("2026-12-06T22:00:00Z"))
    }

    @Test func aSecondScheduleComingDueDoesNotWaitOnTheFirst() {
        let start = Self.date("2026-12-06T21:00:00Z")
        let waiting = PCodeScheduleTickPlan.attemptKey(store: "/a", schedule: "x")
        let state = PCodeScheduleTickState(attempts: [waiting: .init(due: "2026-12-06T21:00:00Z", at: start)])
        let now = start.addingTimeInterval(20)
        let plan = PCodeScheduleTickPlan.make(
            schedules: ["/a": [schedule("x", next: "2026-12-06T21:00:00Z"), schedule("y", next: "2026-12-06T21:00:15Z")]],
            state: state, now: now)
        #expect(plan.projects == ["/a"])
        // One `run-due` starts both, so both count as tried now.
        #expect(Set(plan.attempts.values.map(\.at)) == [now])
        #expect(plan.attempts.count == 2)
    }

    @Test func aClockSetBackDoesNotStrandADueSchedule() {
        let start = Self.date("2026-12-06T21:00:00Z")
        let key = PCodeScheduleTickPlan.attemptKey(store: "/a", schedule: "x")
        let state = PCodeScheduleTickState(attempts: [key: .init(due: "2026-12-06T12:00:00Z", at: start)])
        let plan = PCodeScheduleTickPlan.make(
            schedules: ["/a": [schedule("x", next: "2026-12-06T12:00:00Z")]],
            state: state, now: start.addingTimeInterval(-3600))
        #expect(plan.projects == ["/a"])
    }

    @Test func twoFoldersOfOneRepositoryAreTickedOnce() {
        let now = Self.date("2026-12-06T21:00:00Z")
        let due = [schedule("x", next: "2026-12-06T20:00:00Z")]
        let plan = PCodeScheduleTickPlan.make(
            schedules: ["/repo": due, "/repo/.worktrees/a": due, "/other": due],
            state: .init(), now: now,
            storeKey: { $0.hasPrefix("/repo") ? "store-repo" : "store-other" })
        #expect(plan.projects == ["/other", "/repo"])
        #expect(plan.attempts.count == 2)
    }

    @MainActor
    @Test func theTickerRunsDueProjectsOnceAndAgainWhenTheyAreDueAnew() {
        var now = Self.date("2026-12-06T21:00:00Z")
        var started: [String] = []
        var finish: [() -> Void] = []
        let ticker = PCodeScheduleTicker(now: { now }) { project, done in
            started.append(project)
            finish.append(done)
        }
        // Paths with no checkout behind them: each is its own store.
        let project = "/nonexistent-\(UUID().uuidString)/repo"
        ticker.update([project: [schedule("x", next: "2026-12-06T21:00:00Z")]])
        #expect(started == [project])

        // Changes arriving while `run-due` is going, and its return, start nothing more.
        ticker.update([project: [schedule("x", next: "2026-12-06T21:00:00Z"), schedule("y", next: "2026-12-07T09:00:00Z")]])
        ticker.tick()
        finish.removeFirst()()
        ticker.tick()
        #expect(started == [project])

        // The follower moved it on; the next slot comes due.
        ticker.update([project: [schedule("x", next: "2026-12-06T22:00:00Z")]])
        #expect(started == [project])
        now = Self.date("2026-12-06T22:00:01Z")
        ticker.tick()
        #expect(started == [project, project])
        finish.removeFirst()()
        ticker.update([:])
    }

    // MARK: Old runs

    @Test func onlySettledRunsPastTheNewestFiveAreArchived() {
        var nightly = PCodeSchedule(id: "n", title: "Nightly")
        nightly.runs = ["r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8"]
        var weekly = PCodeSchedule(id: "w", title: "Weekly")
        weekly.runs = ["w1", "w2"]

        #expect(PCodeScheduleStore.runsToArchive([nightly, weekly]) { _ in true } == ["r6", "r7", "r8"])
        // Still working, unread, failed or flagged: left where it is.
        #expect(PCodeScheduleStore.runsToArchive([nightly, weekly]) { $0 != "r7" } == ["r6", "r8"])
        #expect(PCodeScheduleStore.runsToArchive([nightly], keep: 8) { _ in true }.isEmpty)
    }

    @Test func aSessionAScheduleSendsToIsNeverArchived() {
        var poke = PCodeSchedule(id: "p", title: "Poke")
        poke.sessionID = "target"
        poke.runs = ["target", "a", "b", "c", "d", "e", "f"]
        #expect(PCodeScheduleStore.runsToArchive([poke]) { _ in true }.isEmpty)

        // Nor a run another schedule still counts among its newest, or one it sends to.
        var nightly = PCodeSchedule(id: "n", title: "Nightly")
        nightly.runs = ["r1", "r2", "r3", "r4", "r5", "target", "f", "old"]
        #expect(PCodeScheduleStore.runsToArchive([poke, nightly]) { _ in true } == ["old"])
    }

    @Test func expiredSchedulePastEndDateCountsAsEnded() {
        let now = Self.date("2026-12-10T12:00:00Z")
        var finished = PCodeSchedule(
            id: "e1", title: "Ends", rule: "daily 09:00", enabled: false,
            lastStatus: "completed", expiresAt: "2026-12-09T23:59:59Z")
        #expect(finished.hasEnded(now: now))
        #expect(PCodeScheduleStore.nextRunLabel(finished, now: now) == "Ended")

        // Still before its end date: a manually paused schedule stays Paused.
        finished.expiresAt = "2026-12-20T23:59:59Z"
        #expect(!finished.hasEnded(now: now))
        #expect(PCodeScheduleStore.nextRunLabel(finished, now: now) == "Paused")
    }

    @Test func editDraftComparesRuleTextTracksEffortAndRequiresTitle() {
        let existing = PCodeSchedule(
            id: "s1", title: "Morning", prompt: "check", rule: "daily 09:00",
            model: "anthropic:claude", effort: "high")
        let initial = PCodeScheduleDraft(existing)
        #expect(initial.effort == "high")
        var draft = initial
        // Switching to another rule kind, tweaking an unused field, and returning keeps rule.text equal.
        draft.rule.kind = .weekly
        draft.rule.days = [0, 2]
        draft.rule.kind = .daily
        #expect(!draft.hasChanges(from: initial))
        let noOpArgs = PCodeScheduleStore.saveArguments(draft, editing: (existing, initial), projectPath: "/repo")
        #expect(!noOpArgs.contains(where: { $0.hasPrefix("--rule=") || $0.hasPrefix("--effort=") }))

        // Changing effort alone counts as a change and sends `--effort=<level>`.
        draft.effort = "low"
        #expect(draft.hasChanges(from: initial))
        let lowArgs = PCodeScheduleStore.saveArguments(draft, editing: (existing, initial), projectPath: "/repo")
        #expect(lowArgs.contains("--effort=low"))
        #expect(!lowArgs.contains(where: { $0.hasPrefix("--model=") }))

        // Clearing effort sends `--effort=`, and changing model does not touch an unchanged effort.
        draft.effort = ""
        let clearedArgs = PCodeScheduleStore.saveArguments(draft, editing: (existing, initial), projectPath: "/repo")
        #expect(clearedArgs.contains("--effort="))

        draft.effort = initial.effort
        draft.model = "openai:gpt"
        let modelArgs = PCodeScheduleStore.saveArguments(draft, editing: (existing, initial), projectPath: "/repo")
        #expect(modelArgs.contains("--model=openai:gpt"))
        #expect(!modelArgs.contains(where: { $0.hasPrefix("--effort=") }))

        // Clearing title when editing produces a validation message.
        draft.title = "   "
        #expect(draft.problem(requiresTitle: true) != nil)
        #expect(draft.problem(requiresTitle: false) == nil)
    }

    @Test func effortPillStaysVisibleWhenEffortSetAndClearsOnlyForUnsupportedModels() {
        // Supported model shows the pill even when effort is inherited (empty).
        #expect(PCodeTaskEffortPill.showsPill(effectiveModel: "anthropic:claude-opus-5-5", effort: ""))
        // Unsupported or unknown/unqualified model hides the pill when no effort is set...
        #expect(!PCodeTaskEffortPill.showsPill(effectiveModel: "", effort: ""))
        #expect(!PCodeTaskEffortPill.showsPill(effectiveModel: "anthropic:claude-haiku-4-5", effort: ""))
        // ...but keeps an explicitly set effort visible so the user can see or clear it.
        #expect(PCodeTaskEffortPill.showsPill(effectiveModel: "", effort: "high"))
        #expect(PCodeTaskEffortPill.showsPill(effectiveModel: "claude-opus-5-5", effort: "high"))
        #expect(PCodeTaskEffortPill.showsPill(effectiveModel: "anthropic:claude-haiku-4-5", effort: "high"))

        // Switching to a known unsupported model clears effort; switching to a supported
        // model or clearing to an unknown project default preserves it.
        #expect(PCodeTaskEffortPill.effortAfterModelChange(
            currentEffort: "high", resolvedModel: "anthropic:claude-haiku-4-5") == "")
        #expect(PCodeTaskEffortPill.effortAfterModelChange(
            currentEffort: "high", resolvedModel: "anthropic:claude-opus-5-5") == "high")
        #expect(PCodeTaskEffortPill.effortAfterModelChange(
            currentEffort: "high", resolvedModel: "") == "high")
    }

    @MainActor
    @Test func synchronousRunnerCallbackDoesNotDoubleStartLaterProjects() {
        let now = Self.date("2026-12-06T21:00:00Z")
        var started: [String] = []
        let ticker = PCodeScheduleTicker(now: { now }) { project, done in
            started.append(project)
            done()
        }
        let a = "/nonexistent-\(UUID().uuidString)/a"
        let b = "/nonexistent-\(UUID().uuidString)/b"
        ticker.update([
            a: [schedule("x", next: "2026-12-06T21:00:00Z")],
            b: [schedule("y", next: "2026-12-06T21:00:00Z")],
        ])
        #expect(started.sorted() == [a, b].sorted())
        #expect(started.count == 2)
        ticker.update([:])
    }
}
