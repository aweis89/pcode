import Foundation
import Testing
@testable import Pcode

/// A pane's title and activity from `hosts/<id>.json` or the terminal's OSC reports.
struct PCodePaneStateTests {
    private static func entry(_ fields: [String: Any]) -> Data {
        let base: [String: Any] = [
            "id": "h1", "pid": 4242, "model": "m", "workspace": "/w", "protocol": 3,
            "session_id": "s1", "forked_from": "", "state": "idle", "title": "Fix the bug",
            "last_prompt": "go", "started": 1.0, "updated": 2.0, "log": "", "turns": 3,
            "outcome": "done", "attached": 1, "unseen": false, "held": "", "code": "", "python": "",
        ]
        return try! JSONSerialization.data(withJSONObject: base.merging(fields) { $1 })
    }

    private static func status(
        state: String = "idle", title: String = "Fix the bug", outcome: String = "done",
        turns: Int = 3, hostID: String = "h1", updated: Double = 2, waitingForUser: Bool = false
    ) -> PCodeHostStatus {
        PCodeHostStatus(
            hostID: hostID, pid: 4242, sessionID: "s1", state: state, title: title,
            outcome: outcome, turns: turns, unseen: false, updated: updated, waitingForUser: waitingForUser)
    }

    // MARK: - Parsing

    @Test func parsesHostEntry() {
        let parsed = PCodeHostStatus.parse(Self.entry(["state": "working", "unseen": true, "waiting_for_user": true]))
        #expect(parsed == PCodeHostStatus(
            hostID: "h1", pid: 4242, sessionID: "s1", state: "working", title: "Fix the bug",
            outcome: "done", turns: 3, unseen: true, updated: 2, waitingForUser: true))
        #expect(parsed?.isWorking == true)
        #expect(parsed?.waitingForUser == true)
    }

    @Test func parseToleratesMissingOptionalFields() {
        let data = try! JSONSerialization.data(withJSONObject: ["id": "h2", "pid": 7, "session_id": "s2"])
        let parsed = PCodeHostStatus.parse(data)
        #expect(parsed?.state == "" && parsed?.title == "" && parsed?.turns == 0 && parsed?.unseen == false)
    }

    @Test func parseRejectsUnusableEntries() {
        #expect(PCodeHostStatus.parse(Self.entry(["session_id": ""])) == nil)
        #expect(PCodeHostStatus.parse(Self.entry(["state": "stopped"])) == nil)
        #expect(PCodeHostStatus.parse(Self.entry(["pid": 0])) == nil)
        #expect(PCodeHostStatus.parse(Self.entry(["id": "../evil"])) == nil)
        #expect(PCodeHostStatus.parse(Data("not json".utf8)) == nil)
    }

    @Test func latestEntryWinsForOneSession() {
        let older = Self.status(hostID: "a", updated: 1)
        let newer = Self.status(hostID: "b", updated: 5)
        #expect(PCodeHostStatus.bySession([newer, older])["s1"]?.hostID == "b")
        #expect(PCodeHostStatus.bySession([older, newer])["s1"]?.hostID == "b")
    }

    // MARK: - Unhosted: OSC only, as before

    @Test func unhostedPaneFollowsOSC() {
        var r = PCodePaneStateResolver()
        r.oscTitle = "osc title"
        #expect(r.title == "osc title" && r.activity == .idle)
        for activity: PCodeSessionPane.Activity in [.running, .failed, .idle, .failed] {
            r.setOSCActivity(activity)
            #expect(r.activity == activity)
        }
        #expect(r.dismissedTurns == nil)
    }

    // MARK: - Hosted: host first

    @Test func hostTitleWinsAndEmptyFallsBackToOSC() {
        var r = PCodePaneStateResolver()
        r.oscTitle = "👻"
        r.setHost(Self.status(title: "Named session"))
        #expect(r.title == "Named session")
        r.setHost(Self.status(title: ""))
        #expect(r.title == "👻")
        r.setHost(nil)
        #expect(r.title == "👻")
    }

    @Test func hostWorkingIsRunningWithoutOSC() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(state: "working"))
        #expect(r.activity == .running)
        r.setHost(Self.status(state: "idle", outcome: "done", turns: 4))
        #expect(r.activity == .idle)
    }

    @Test func oscRunningCoversCommandsTheHostDoesNotReport() {
        // A `!command` at the prompt: the host stays idle, the terminal shows progress.
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(state: "idle"))
        r.setOSCActivity(.running)
        #expect(r.activity == .running)
        r.setOSCActivity(.idle)
        #expect(r.activity == .idle)
    }

    @Test func finishedHostTurnDoesNotWaitForStaleOSCRunningTick() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(state: "working", turns: 3))
        r.setOSCActivity(.running)
        #expect(r.activity == .running)
        // The host finishes the turn up to 1s before TabProgress's next tick clears OSC 9;4.
        r.setHost(Self.status(state: "idle", outcome: "done", turns: 4))
        #expect(r.activity == .idle)
        // A failed turn also shows `.failed` immediately and can be dismissed before the OSC tick.
        r.setHost(Self.status(state: "working", turns: 4))
        r.setOSCActivity(.running)
        r.setHost(Self.status(state: "idle", outcome: "failed", turns: 5))
        #expect(r.activity == .failed)
        r.dismissFailure()
        #expect(r.activity == .idle)
        #expect(r.dismissedTurns == 5)
    }

    @Test func hostFailedShowsUntilExplicitlyDismissedThenNextFailureShowsAgain() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(state: "idle", outcome: "failed", turns: 4))
        #expect(r.activity == .failed)
        r.setOSCActivity(.failed)
        #expect(r.activity == .failed)
        // A stray keypress clearing OSC progress no longer wipes the failure mark.
        r.setOSCActivity(.idle)
        #expect(r.activity == .failed)
        #expect(r.dismissedTurns == nil)
        // Explicit dismissal clears the mark, and Restore Error brings it back.
        r.dismissFailure()
        #expect(r.activity == .idle)
        #expect(r.dismissedTurns == 4)
        // The host rewriting its entry for other reasons keeps it dismissed.
        r.setHost(Self.status(state: "idle", title: "renamed", outcome: "failed", turns: 4))
        #expect(r.activity == .idle)
        r.restoreFailure()
        #expect(r.activity == .failed)
        r.dismissFailure()
        #expect(r.activity == .idle)
        // The next turn runs and fails too.
        r.setHost(Self.status(state: "working", outcome: "failed", turns: 4))
        #expect(r.activity == .running)
        r.setHost(Self.status(state: "idle", outcome: "failed", turns: 5))
        #expect(r.activity == .failed)
    }

    @Test func waitingBeatsRunningAndFailed() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(state: "working", waitingForUser: true))
        #expect(r.activity == .waiting)
        r.setHost(Self.status(state: "working", waitingForUser: false))
        #expect(r.activity == .running)
        // Local composer waiting (e.g. approval card or trust prompt) also takes precedence.
        r.setOSCActivity(.waiting)
        #expect(r.activity == .waiting)
    }

    @Test func failedToRunningIsNotADismissal() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(outcome: "failed", turns: 4))
        r.setOSCActivity(.failed)
        r.setOSCActivity(.running)
        #expect(r.dismissedTurns == nil)
        #expect(r.activity == .running)
    }

    @Test func newHostForgetsDismissal() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(outcome: "failed", turns: 4))
        r.dismissFailure()
        #expect(r.activity == .idle)
        r.setHost(Self.status(outcome: "failed", turns: 4, hostID: "h2"))
        #expect(r.dismissedTurns == nil)
        #expect(r.activity == .failed)
    }

    @Test func cancelledOutcomeIsIdleWhileInterruptedIsFailed() {
        var r = PCodePaneStateResolver()
        r.setHost(Self.status(outcome: "cancelled"))
        #expect(r.activity == .idle)
        r.setHost(Self.status(outcome: "interrupted"))
        #expect(r.activity == .failed)
    }

    @Test func stoppedUnseenReadsOnlyValidUnseenStoppedHosts() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-stopped-test-\(UUID().uuidString)", isDirectory: true)
        let stopped = dir.appendingPathComponent("stopped", isDirectory: true)
        try FileManager.default.createDirectory(at: stopped, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data(#"{"id":"h1","pid":1,"session_id":"s1","state":"stopped","unseen":true,"turns":3,"updated":42.5}"#.utf8)
            .write(to: stopped.appendingPathComponent("s1.json"))
        try Data(#"{"id":"h2","pid":2,"session_id":"s2","state":"stopped","unseen":false,"turns":1,"updated":10.0}"#.utf8)
            .write(to: stopped.appendingPathComponent("s2.json"))
        try Data(#"{"id":"h3","pid":3,"session_id":"other","state":"stopped","unseen":true,"turns":2,"updated":99.0}"#.utf8)
            .write(to: stopped.appendingPathComponent("s3.json"))
        // Legacy stopped file missing "turns": still read, with nil turns and nil hostUnseenToken.
        try Data(#"{"id":"h4","pid":4,"session_id":"s4","state":"stopped","unseen":true,"updated":55.0}"#.utf8)
            .write(to: stopped.appendingPathComponent("s4.json"))

        let result = PCodeHostStatus.stoppedUnseen(in: dir)
        #expect(result == ["s1": 42.5, "s4": 55.0])
        let entries = PCodeHostStatus.stoppedUnseenEntries(in: dir)
        #expect(entries == [
            "s1": PCodeHostStatus.StoppedUnseenEntry(hostID: "h1", updated: 42.5, turns: 3),
            "s4": PCodeHostStatus.StoppedUnseenEntry(hostID: "h4", updated: 55.0, turns: nil),
        ])
        #expect(entries["s1"]?.hostUnseenToken == "h1:3")
        #expect(entries["s4"]?.hostUnseenToken == nil)
        #expect(
            PCodeHostStatus.stoppedUnseenEntry(forSessionID: "s1", in: dir)
                == PCodeHostStatus.StoppedUnseenEntry(hostID: "h1", updated: 42.5, turns: 3)
        )
        #expect(PCodeHostStatus.stoppedUnseenEntry(forSessionID: "s2", in: dir) == nil)
        #expect(PCodeHostStatus.stoppedUnseenEntry(forSessionID: "missing", in: dir) == nil)
    }

    @Test func sidebarStatusResolvesDiskLiveAndAcknowledgedStates() throws {
        func makeInfo(_ status: String, turns: Int = 2) throws -> PCodeSessionInfo {
            let json = """
            {"id":"s1","workspace":"/tmp/p","updated":"2026-11-26T01:00:00+00:00","turns":\(turns),"status":"\(status)"}
            """
            return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
        }

        // Disk-only states: crashed "running" (no working host / no lock) -> failed; CLI-locked "running" -> running.
        #expect(PCodeSidebarStatus.diskActivity(status: "complete", isHostWorking: false, isLockHeld: false) == .idle)
        #expect(PCodeSidebarStatus.diskActivity(status: "cancelled", isHostWorking: false, isLockHeld: false) == .idle)
        #expect(PCodeSidebarStatus.diskActivity(status: "failed", isHostWorking: false, isLockHeld: false) == .failed)
        #expect(PCodeSidebarStatus.diskActivity(status: "interrupted", isHostWorking: false, isLockHeld: false) == .failed)
        #expect(PCodeSidebarStatus.diskActivity(status: "running", isHostWorking: false, isLockHeld: false) == .failed)
        #expect(PCodeSidebarStatus.diskActivity(status: "running", isHostWorking: false, isLockHeld: true) == .running)
        #expect(PCodeSidebarStatus.diskActivity(status: "running", isHostWorking: true, isLockHeld: false) == .running)

        // Idle live host holding `.lock` over a crashed `status: "running"` session resolves to
        // `.failed` ("Session ended mid-turn"), never `.running` (Finding #9).
        let crashedRunningInfo = try makeInfo("running", turns: 2)
        let idleHost = Self.status(state: "idle", outcome: "", turns: 0)
        let idleResolved = PCodeSidebarStatus.resolve(host: idleHost, info: crashedRunningInfo, isLockHeld: true)
        #expect(idleResolved.activity == .failed)
        #expect(idleResolved.hasUnderlyingFailure && !idleResolved.isFailureAcknowledged)
        #expect(idleResolved.failureReason == "Session ended mid-turn")

        let startingHost = Self.status(state: "starting", outcome: "", turns: 0)
        let startingResolved = PCodeSidebarStatus.resolve(host: startingHost, info: crashedRunningInfo, isLockHeld: true)
        #expect(startingResolved.activity == .failed)
        #expect(startingResolved.failureReason == "Session ended mid-turn")

        // Working live host with `status: "running"` stays `.running`.
        let workingHost = Self.status(state: "working", outcome: "", turns: 0)
        #expect(PCodeSidebarStatus.resolve(host: workingHost, info: crashedRunningInfo, isLockHeld: true).activity == .running)

        // Plain CLI session (`host == nil`) holding `.lock` with `status: "running"` stays `.running`.
        let cliRunning = PCodeSidebarStatus.resolve(host: nil, info: crashedRunningInfo, isLockHeld: true)
        #expect(cliRunning.activity == .running && !cliRunning.hasUnderlyingFailure)
        let cliCrashed = PCodeSidebarStatus.resolve(host: nil, info: crashedRunningInfo, isLockHeld: false)
        #expect(cliCrashed.activity == .failed && cliCrashed.failureReason == "Session ended mid-turn")

        // Persisted failure survives waking a fresh host (outcome == "").
        let failedInfo = try makeInfo("failed", turns: 3)
        let freshHost = Self.status(state: "idle", outcome: "", turns: 0)
        let woken = PCodeSidebarStatus.resolve(host: freshHost, info: failedInfo)
        #expect(woken.activity == .failed)
        #expect(woken.hasUnderlyingFailure && !woken.isFailureAcknowledged)

        // Acknowledged failure suppresses red dot while still offering Restore Error.
        let token = PCodeSidebarStatus.failureToken(turns: 3, status: "failed")
        let cleared = PCodeSidebarStatus.resolve(host: freshHost, info: failedInfo, acknowledgedToken: token)
        #expect(cleared.activity == .idle)
        #expect(cleared.hasUnderlyingFailure && cleared.isFailureAcknowledged)

        // A calm completed turn on the live host clears failure even before history reloads.
        let calmHost = Self.status(state: "idle", outcome: "done", turns: 1)
        let calm = PCodeSidebarStatus.resolve(host: calmHost, info: failedInfo)
        #expect(calm.activity == .idle && !calm.hasUnderlyingFailure)

        // Live pane connection failure overrides idle disk state and respects paneErrorDismissed.
        let okInfo = try makeInfo("complete", turns: 3)
        let deadPane = PCodeSidebarStatus.resolve(
            paneActivity: .failed, paneFailureReason: "The session host stopped.", info: okInfo)
        #expect(deadPane.activity == .failed && deadPane.failureReason == "The session host stopped.")
        let deadPaneDismissed = PCodeSidebarStatus.resolve(
            paneActivity: .failed, paneFailureReason: "The session host stopped.", info: okInfo, paneErrorDismissed: true)
        #expect(deadPaneDismissed.activity == .idle && deadPaneDismissed.isFailureAcknowledged)

        // Waiting takes precedence over running and failure.
        let waitingHost = Self.status(state: "working", waitingForUser: true)
        let waiting = PCodeSidebarStatus.resolve(host: waitingHost, info: failedInfo)
        #expect(waiting.activity == .waiting)
    }

    @Test func hostLookupAndStopHostCoverUnsavedAndSavedHosts() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-host-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // h1: brand-new host before turn 1 (empty session_id); h2: saved session s2.
        let h1 = #"{"id":"8f3a1b2c","pid":101,"session_id":"","state":"idle"}"#
        let h2 = #"{"id":"1234abcd","pid":202,"session_id":"s2","state":"working"}"#
        let stopped = #"{"id":"deadbeef","pid":303,"session_id":"s3","state":"stopped"}"#
        try Data(h1.utf8).write(to: dir.appendingPathComponent("8f3a1b2c.json"))
        try Data(h2.utf8).write(to: dir.appendingPathComponent("1234abcd.json"))
        try Data(stopped.utf8).write(to: dir.appendingPathComponent("deadbeef.json"))

        let entries = PCodeSessionInfo.liveHostEntries(in: dir, isAlive: { $0 == 101 || $0 == 202 || $0 == 303 })
        #expect(Set(entries.map(\.id)) == ["8f3a1b2c", "1234abcd"])

        var signalled: [Int32] = []
        let byHost = PCodeWorkspace.stopHost(
            hostID: "8f3a1b2c",
            sessionID: nil,
            in: dir,
            isAlive: { _ in true },
            signal: { signalled.append($0) })
        #expect(byHost == [101] && signalled == [101])

        signalled.removeAll()
        let bySession = PCodeWorkspace.stopHost(
            hostID: nil,
            sessionID: "s2",
            in: dir,
            isAlive: { _ in true },
            signal: { signalled.append($0) })
        #expect(bySession == [202] && signalled == [202])
    }

    @Test func liveHostTargetReadsShowThinkingFromHostEntry() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-host-thinking-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hOff = #"{"id":"1111aaaa","pid":101,"session_id":"sess-off","state":"idle","show_thinking":"off"}"#
        let hOn = #"{"id":"2222bbbb","pid":202,"session_id":"sess-on","state":"working","show_thinking":"scrollback"}"#
        let hLegacy = #"{"id":"3333cccc","pid":303,"session_id":"sess-legacy","state":"idle"}"#
        try Data(hOff.utf8).write(to: dir.appendingPathComponent("1111aaaa.json"))
        try Data(hOn.utf8).write(to: dir.appendingPathComponent("2222bbbb.json"))
        try Data(hLegacy.utf8).write(to: dir.appendingPathComponent("3333cccc.json"))

        let offBySession = PCodeSessionInfo.liveHostTarget(
            forSessionID: "sess-off", hostID: nil, in: dir, isAlive: { _ in true })
        #expect(offBySession?.hostID == "1111aaaa")
        #expect(offBySession?.showThinking == "off")

        let onByHost = PCodeSessionInfo.liveHostTarget(
            forSessionID: nil, hostID: "2222bbbb", in: dir, isAlive: { _ in true })
        #expect(onByHost?.hostID == "2222bbbb")
        #expect(onByHost?.showThinking == "scrollback")

        let legacy = PCodeSessionInfo.liveHostTarget(
            forSessionID: "sess-legacy", hostID: nil, in: dir, isAlive: { _ in true })
        #expect(legacy?.hostID == "3333cccc")
        #expect(legacy?.showThinking == nil)

        // Initial visibility uses the live host entry's mode over the global default.
        #expect(PCodeThinkingVisibility.initialVisibility(
            sessionID: "sess-off", hostID: nil, in: dir,
            isAlive: { _ in true }, defaultVisibility: { true }) == false)
        #expect(PCodeThinkingVisibility.initialVisibility(
            sessionID: "sess-on", hostID: nil, in: dir,
            isAlive: { _ in true }, defaultVisibility: { false }) == true)
        #expect(PCodeThinkingVisibility.initialVisibility(
            sessionID: "sess-legacy", hostID: nil, composerMode: "off", in: dir,
            isAlive: { _ in true }, defaultVisibility: { true }) == false)
        #expect(PCodeThinkingVisibility.initialVisibility(
            sessionID: "sess-stopped", hostID: nil, in: dir,
            isAlive: { _ in true }, defaultVisibility: { false }) == false)
    }

    @Test func sessionSplitKeepsCancelledFirstTurnAndDropsUnusedNewSession() throws {
        func makeInfo(_ id: String, status: String, turns: Int, title: String? = nil) throws -> PCodeSessionInfo {
            let titlePart = title.map { #","title":"\#($0)""# } ?? ""
            let json = """
            {"id":"\(id)","workspace":"/tmp/p","updated":"2026-12-05T21:15:00+00:00","turns":\(turns),"status":"\(status)"\(titlePart)}
            """
            return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
        }

        let infos = try [
            makeInfo("cancelled-t1", status: "cancelled", turns: 0),
            makeInfo("titled-t0", status: "new", turns: 0, title: "Draft label"),
            makeInfo("unused-new", status: "new", turns: 0),
            makeInfo("hosted-new", status: "new", turns: 0),
            makeInfo("completed", status: "complete", turns: 1),
        ]
        let (listed, archived) = PCodeSessionInfo.split(infos, hosted: ["hosted-new"])
        #expect(archived.isEmpty)
        #expect(listed.map(\.id) == ["cancelled-t1", "titled-t0", "hosted-new", "completed"])

        let recents = PCodeBlankPane.recentSessions(infos, project: "/tmp/p", openIDs: [])
        #expect(recents.map(\.id) == ["cancelled-t1", "titled-t0", "completed"])
    }

    @Test func turnCycleIgnoresPreTurnTrustWaitAndTracksMidTurnApproval() {
        var cycle = PCodePaneStateResolver.TurnCycle()
        #expect(!cycle.turnInProgress)

        // Opening an untrusted folder shows `.waiting` (`.needsTrust`, `isTrustPrompt: true`)
        // without starting a turn; answering "Not now" returns to `.idle` (or `.failed` for an
        // old failed session) without firing `started` or `finished` (Finding #11 / #12).
        #expect(cycle.advance(to: .waiting, isTrustPrompt: true) == .init(started: false, finished: false))
        #expect(!cycle.turnInProgress)
        #expect(cycle.advance(to: .idle) == .init(started: false, finished: false))
        #expect(!cycle.turnInProgress)
        #expect(cycle.advance(to: .waiting, isTrustPrompt: true) == .init(started: false, finished: false))
        #expect(cycle.advance(to: .failed) == .init(started: false, finished: false))
        #expect(!cycle.turnInProgress)

        // Attaching to a host already parked on a mid-turn approval (or hitting approval within
        // the coalesce window) jumps `.idle -> .waiting` with `isTrustPrompt: false`, marking the
        // turn in progress so settling directly to `.idle` or `.failed` finishes the turn.
        #expect(cycle.advance(to: .waiting, isTrustPrompt: false) == .init(started: true, finished: false))
        #expect(cycle.turnInProgress)
        #expect(cycle.advance(to: .waiting, isTrustPrompt: false) == .init(started: false, finished: false))
        #expect(cycle.advance(to: .idle) == .init(started: false, finished: true))
        #expect(!cycle.turnInProgress)

        #expect(cycle.advance(to: .waiting, isTrustPrompt: false) == .init(started: true, finished: false))
        #expect(cycle.turnInProgress)
        #expect(cycle.advance(to: .failed) == .init(started: false, finished: true))
        #expect(!cycle.turnInProgress)

        // Real turn starts when entering `.running`, stays in progress across mid-turn
        // `.waiting` approvals, and finishes once on `.idle`.
        #expect(cycle.advance(to: .running) == .init(started: true, finished: false))
        #expect(cycle.turnInProgress)
        #expect(cycle.advance(to: .waiting, isTrustPrompt: false) == .init(started: false, finished: false))
        #expect(cycle.turnInProgress)
        #expect(cycle.advance(to: .running) == .init(started: false, finished: false))
        #expect(cycle.turnInProgress)
        #expect(cycle.advance(to: .idle) == .init(started: false, finished: true))
        #expect(!cycle.turnInProgress)
        // Redundant `.idle` / `.failed` after finish does not re-fire `finished`.
        #expect(cycle.advance(to: .idle) == .init(started: false, finished: false))
        #expect(cycle.advance(to: .failed) == .init(started: false, finished: false))

        // Mid-turn approval settling directly to `.failed` or `.idle` still completes the turn.
        #expect(cycle.advance(to: .running) == .init(started: true, finished: false))
        #expect(cycle.advance(to: .waiting, isTrustPrompt: false) == .init(started: false, finished: false))
        #expect(cycle.advance(to: .failed) == .init(started: false, finished: true))
        #expect(!cycle.turnInProgress)

        #expect(cycle.advance(to: .running) == .init(started: true, finished: false))
        #expect(cycle.advance(to: .waiting, isTrustPrompt: false) == .init(started: false, finished: false))
        #expect(cycle.advance(to: .idle) == .init(started: false, finished: true))
        #expect(!cycle.turnInProgress)
    }

    @Test func commandsOutlastingTheTurnAreReportedOnlyWhileIdle() throws {
        func resolution(_ state: String, _ extra: [String: Any] = [:]) throws -> PCodeSidebarStatus.Resolution {
            let host = try #require(PCodeHostStatus.parse(Self.entry(
                ["state": state, "outcome": "done", "running_commands": 2].merging(extra) { $1 })))
            return PCodeSidebarStatus.resolve(host: host)
        }
        #expect(try resolution("idle").activity == .idle)
        #expect(try resolution("idle").runningCommands == 2)
        #expect(try resolution("working").runningCommands == 0)
        #expect(try resolution("idle", ["outcome": "failed"]).runningCommands == 0)
        #expect(PCodeSidebarStatus.commandsLabel(1) == "Waiting on 1 command")
        #expect(PCodeSidebarStatus.commandsLabel(0) == nil)
    }
}
