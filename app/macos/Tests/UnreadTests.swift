import Combine
import CoreGraphics
import Foundation
import Testing
@testable import Pcode

@Suite
struct UnreadTests {
    @Test func idlePreviewKeepsDraftsPinsAndAnOlderSelection() {
        let rows = Array(0..<20)
        let visible = SidebarPreview.rows(rows, priority: { $0 < 3 }, selected: { $0 == 17 })
        #expect(visible == Array(0..<15) + [17])
        let short = Array(0..<12)
        #expect(SidebarPreview.rows(short, priority: { _ in false }, selected: { $0 == 1 }) == short)
    }

    @Test func keyPrefersSessionIDOverPaneID() {
        let paneID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        #expect(Unread.key(sessionID: "abc", paneID: paneID) == "s:abc")
        #expect(Unread.key(sessionID: "", paneID: paneID) == "p:\(paneID.uuidString)")
        #expect(Unread.key(sessionID: nil, paneID: paneID) == "p:\(paneID.uuidString)")
        #expect(Unread.key(sessionID: nil, paneID: nil) == "")
    }

    @Test func filterOrderSortsNewestFinishedFirstAndKeepsSticky() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 3000)
        let candidates = [
            UnreadCandidate(key: "s:newest", finishedAt: t3, unread: true),
            UnreadCandidate(key: "s:read-sticky", finishedAt: t2, unread: false),
            UnreadCandidate(key: "s:read-other", finishedAt: t1, unread: false),
            UnreadCandidate(key: "s:oldest", finishedAt: t1, unread: true),
            UnreadCandidate(key: "s:nodate", finishedAt: nil, unread: true),
        ]
        #expect(
            Unread.filterOrder(candidates, sticky: "s:read-sticky")
                == ["s:newest", "s:read-sticky", "s:oldest", "s:nodate"]
        )
        // Without sticky, read rows are excluded.
        #expect(
            Unread.filterOrder(candidates, sticky: nil)
                == ["s:newest", "s:oldest", "s:nodate"]
        )
    }

    @Test func filterOrderDeduplicatesAndPreservesOrderOnTies() {
        let t = Date(timeIntervalSince1970: 1000)
        let candidates = [
            UnreadCandidate(key: "s:a", finishedAt: t, unread: true),
            UnreadCandidate(key: "s:b", finishedAt: t, unread: true),
            UnreadCandidate(key: "s:a", finishedAt: t, unread: true),
        ]
        #expect(Unread.filterOrder(candidates) == ["s:a", "s:b"])
    }

    @Test func stickyTracksOnlyShownSelection() {
        #expect(Unread.sticky(afterSelecting: "s:a", shown: ["s:a", "s:b"]) == "s:a")
        #expect(Unread.sticky(afterSelecting: "s:c", shown: ["s:a", "s:b"]) == nil)
        #expect(Unread.sticky(afterSelecting: nil, shown: ["s:a"]) == nil)
    }

    @Test func neighbourWrapsForwardAndBackward() {
        let order = ["s:1", "s:2", "s:3", "s:4"]
        let unread: Set<String> = ["s:2", "s:4"]

        #expect(Unread.neighbour(in: order, unread: unread, current: "s:1", forward: true) == "s:2")
        #expect(Unread.neighbour(in: order, unread: unread, current: "s:2", forward: true) == "s:4")
        #expect(Unread.neighbour(in: order, unread: unread, current: "s:4", forward: true) == "s:2")

        #expect(Unread.neighbour(in: order, unread: unread, current: "s:4", forward: false) == "s:2")
        #expect(Unread.neighbour(in: order, unread: unread, current: "s:2", forward: false) == "s:4")
        #expect(Unread.neighbour(in: order, unread: unread, current: "s:1", forward: false) == "s:4")

        // When current is the only unread row, returns nil.
        #expect(Unread.neighbour(in: order, unread: ["s:2"], current: "s:2", forward: true) == nil)
        // When current is missing from order, picks first (forward) or last (backward).
        #expect(Unread.neighbour(in: order, unread: unread, current: nil, forward: true) == "s:2")
        #expect(Unread.neighbour(in: order, unread: unread, current: nil, forward: false) == "s:4")
    }

    /// The open reply left once read; Next and Previous go on from where it was.
    @Test func steppingGoesOnFromWhereAReadRowWas() {
        let before = ["s:1", "s:2", "s:3", "s:4", "s:old"]
        #expect(Unread.order(["s:1", "s:3", "s:4"], placing: "s:2", asIn: before) == ["s:1", "s:2", "s:3", "s:4"])
        #expect(Unread.order(["s:1", "s:3", "s:2"], placing: "s:2", asIn: before) == ["s:1", "s:2", "s:3"])
        // The one after it is gone too, or it was the last.
        #expect(Unread.order(["s:1", "s:4"], placing: "s:2", asIn: before) == ["s:1", "s:2", "s:4"])
        #expect(Unread.order(["s:1", "s:2"], placing: "s:4", asIn: before) == ["s:1", "s:2", "s:4"])
        #expect(Unread.order(["s:1"], placing: "s:new", asIn: before) == nil)
    }

    @Test func dwellAndFinishedResponseRules() {
        let start = Date(timeIntervalSince1970: 500)
        #expect(!Unread.dwellElapsed(viewedSince: nil, now: start))
        #expect(!Unread.dwellElapsed(viewedSince: start, now: start.addingTimeInterval(0.5)))
        #expect(Unread.dwellElapsed(viewedSince: start, now: start.addingTimeInterval(1.0)))

        #expect(Unread.finishedResponseStaysRead(viewed: true, alreadyUnread: false))
        #expect(!Unread.finishedResponseStaysRead(viewed: true, alreadyUnread: true))
        #expect(!Unread.finishedResponseStaysRead(viewed: false, alreadyUnread: false))
    }

    @Test func badgeLabelAndCountDescription() {
        #expect(Unread.badgeLabel(0) == nil)
        #expect(Unread.badgeLabel(-1) == nil)
        #expect(Unread.badgeLabel(3) == "3")
        #expect(Unread.badgeLabel(99) == "99")
        #expect(Unread.badgeLabel(100) == "99+")

        #expect(Unread.countDescription(0) == "No unread sessions")
        #expect(Unread.countDescription(1) == "1 unread session")
        #expect(Unread.countDescription(4) == "4 unread sessions")
    }

    @Test func unreadBoundaryRoundTripAndFirstNewIndex() {
        let pos = UnreadBoundary.Position(prompts: 2, complete: true)
        #expect(pos.encoded == "2:1")
        #expect(UnreadBoundary.Position(encoded: "2:1") == pos)
        #expect(UnreadBoundary.Position(encoded: "0:0") == UnreadBoundary.Position(prompts: 0, complete: false))
        #expect(UnreadBoundary.Position(encoded: "bad") == nil)
        #expect(UnreadBoundary.Position(encoded: "-1:1") == nil)

        // Rows: [prompt0, resp0, prompt1, resp1, prompt2, resp2]
        let isPrompt = [true, false, true, false, true, false]
        // Seen 2 completed prompts -> next prompt is index 4.
        #expect(UnreadBoundary.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 2, complete: true)) == 4)
        // Seen 3 completed prompts -> nothing new.
        #expect(UnreadBoundary.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 3, complete: true)) == nil)
        // Seen 2 prompts mid-turn -> response starts at index 3.
        #expect(UnreadBoundary.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 2, complete: false)) == 3)
        // Seen 0 prompts -> nil.
        #expect(UnreadBoundary.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 0, complete: true)) == nil)
    }

    @Test func unreadBoundaryShouldScrollOnlyWhenNewContentOverflowsViewport() {
        #expect(!UnreadBoundary.shouldScrollToBoundary(boundaryY: 800, contentHeight: 1000, viewportHeight: 500))
        #expect(UnreadBoundary.shouldScrollToBoundary(boundaryY: 200, contentHeight: 1000, viewportHeight: 500))
        #expect(!UnreadBoundary.shouldScrollToBoundary(boundaryY: 0, contentHeight: 1000, viewportHeight: 0))
    }

    @Test func reconcileTurnCountsSeedsFirstLaunchAndDetectsTurnsAcrossRestarts() {
        // First launch: seeds existing sessions and stale stopped-host files without flooding
        // unread, while preserving currentUnseen.
        let seeded = Unread.reconcileTurnCounts(
            sessions: [("s1", 3), ("s2", 2)],
            lastSeenTurns: [:],
            seeded: false,
            currentUnseen: ["s2"],
            viewedSessionID: nil,
            stoppedUnseen: ["s3": 100.0])
        #expect(seeded.newlyUnseen.isEmpty)
        #expect(seeded.lastSeenTurns == ["s1": 3, "s2": 1])
        #expect(seeded.stoppedAbsorbed == ["s3": 100.0])

        // After restart: s1 completed a 4th turn while app was down -> newlyUnseen.
        // s2 was already unread (lastSeenTurns == 1 < turns == 2), so it stays flagged until marked read.
        // s4 is a brand-new CLI session unknown to the app -> baselined, not flagged unread.
        // s3's stale stopped file was already absorbed -> not flagged; s5 is a new stopped unseen host -> flagged.
        let afterRestart = Unread.reconcileTurnCounts(
            sessions: [("s1", 4), ("s2", 2), ("s4", 2)],
            lastSeenTurns: seeded.lastSeenTurns,
            seeded: true,
            currentUnseen: ["s2"],
            viewedSessionID: nil,
            stoppedUnseen: ["s3": 100.0, "s5": 200.0],
            stoppedAbsorbed: seeded.stoppedAbsorbed)
        #expect(afterRestart.newlyUnseen == ["s1", "s2", "s5"])
        #expect(afterRestart.lastSeenTurns["s4"] == 2)
        #expect(afterRestart.stoppedAbsorbed["s5"] == 200.0)

        // Once s2 is marked read (lastSeenTurns["s2"] = 2), only s1 is newly unseen.
        var afterReadS2 = seeded.lastSeenTurns
        afterReadS2["s2"] = 2
        let afterMarkingRead = Unread.reconcileTurnCounts(
            sessions: [("s1", 4), ("s2", 2), ("s4", 2)],
            lastSeenTurns: afterReadS2,
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil,
            stoppedUnseen: ["s3": 100.0],
            stoppedAbsorbed: seeded.stoppedAbsorbed)
        #expect(afterMarkingRead.newlyUnseen == ["s1"])

        // Rewind or `/tree` branch switch lowering turns clamps the baseline so later turns still mark unread.
        let rewound = Unread.reconcileTurnCounts(
            sessions: [("s1", 1)],
            lastSeenTurns: ["s1": 4],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil)
        #expect(rewound.newlyUnseen.isEmpty)
        #expect(rewound.lastSeenTurns["s1"] == 1)

        // If the user is actively viewing s1 (and it wasn't already unread), its turn count advances cleanly.
        let viewed = Unread.reconcileTurnCounts(
            sessions: [("s1", 4)],
            lastSeenTurns: ["s1": 3],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: "s1")
        #expect(viewed.newlyUnseen.isEmpty)
        #expect(viewed.lastSeenTurns["s1"] == 4)
    }

    @Test func dismissedHostsSurviveEmptyStartupScanAndIdleStopWithoutCollidingAcrossHosts() {
        let hostH1Turn1 = HostStatus(
            hostID: "aaaa1111", pid: 42, sessionID: "s1",
            state: "idle", title: "T", outcome: "done",
            turns: 1, unseen: true, updated: 100)
        let hostH1Attached = HostStatus(
            hostID: "aaaa1111", pid: 42, sessionID: "s1",
            state: "idle", title: "T", outcome: "done",
            turns: 1, unseen: false, updated: 105)
        let hostH1Turn2 = HostStatus(
            hostID: "aaaa1111", pid: 42, sessionID: "s1",
            state: "idle", title: "T", outcome: "done",
            turns: 2, unseen: true, updated: 110)
        // A later resumed host process restarts per-host `turns` at 0 -> first finished turn is 1.
        let hostH2Turn1 = HostStatus(
            hostID: "bbbb2222", pid: 43, sessionID: "s1",
            state: "idle", title: "T", outcome: "done",
            turns: 1, unseen: true, updated: 500)

        let dismissed = ["s1": Unread.hostUnseenToken(hostID: "aaaa1111", turns: 1)]

        // Startup emits an empty status map before the first disk scan: persisted dismissals survive.
        #expect(Unread.pruneDismissedHosts(dismissed, liveStatuses: [:]) == dismissed)
        // Same host still reporting unseen at turn 1 stays suppressed and retained.
        #expect(!Unread.hostReportsUnseen(hostH1Turn1, dismissedHostTokens: dismissed))
        #expect(Unread.pruneDismissedHosts(dismissed, liveStatuses: ["s1": hostH1Turn1]) == dismissed)
        // A client attaching clears host.unseen -> drop the dismissal entry.
        #expect(Unread.pruneDismissedHosts(dismissed, liveStatuses: ["s1": hostH1Attached]).isEmpty)
        // A newer turn on the same host reports unseen again and drops the stale dismissal.
        #expect(Unread.hostReportsUnseen(hostH1Turn2, dismissedHostTokens: dismissed))
        #expect(Unread.pruneDismissedHosts(dismissed, liveStatuses: ["s1": hostH1Turn2]).isEmpty)
        // A different resumed host process finishing its own turn 1 is NOT suppressed by H1's token.
        #expect(Unread.hostReportsUnseen(hostH2Turn1, dismissedHostTokens: dismissed))
        #expect(Unread.pruneDismissedHosts(dismissed, liveStatuses: ["s1": hostH2Turn1]).isEmpty)

        // When dismissed host H1 idle-stops at the same (hostID, turns), its stopped file is
        // absorbed without resurrecting unread AND the dismissal token is cleaned up.
        let afterH1IdleStop = Unread.reconcileTurnCounts(
            sessions: [("s1", 6)],
            lastSeenTurns: ["s1": 6],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil,
            stoppedUnseen: ["s1": 300.0],
            stoppedAbsorbed: [:],
            stoppedUnseenTokens: ["s1": Unread.hostUnseenToken(hostID: "aaaa1111", turns: 1)],
            dismissedHostTokens: dismissed)
        #expect(afterH1IdleStop.newlyUnseen.isEmpty)
        #expect(afterH1IdleStop.stoppedAbsorbed["s1"] == 300.0)
        #expect(afterH1IdleStop.dismissedHostTokens.isEmpty)

        // If a different resumed host H2 runs turn 1 and idle-stops while app was down, it still flags unread.
        let afterH2IdleStop = Unread.reconcileTurnCounts(
            sessions: [("s1", 6)],
            lastSeenTurns: ["s1": 6],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil,
            stoppedUnseen: ["s1": 500.0],
            stoppedAbsorbed: ["s1": 300.0],
            stoppedUnseenTokens: ["s1": Unread.hostUnseenToken(hostID: "bbbb2222", turns: 1)],
            dismissedHostTokens: dismissed)
        #expect(afterH2IdleStop.newlyUnseen == ["s1"])
        #expect(afterH2IdleStop.stoppedAbsorbed["s1"] == 500.0)

        // Legacy stopped file missing turns (no token) is never falsely suppressed even if a dismissal exists.
        let legacyStopped = Unread.reconcileTurnCounts(
            sessions: [("s1", 6)],
            lastSeenTurns: ["s1": 6],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil,
            stoppedUnseen: ["s1": 600.0],
            stoppedAbsorbed: ["s1": 300.0],
            stoppedUnseenTokens: [:],
            dismissedHostTokens: dismissed)
        #expect(legacyStopped.newlyUnseen == ["s1"])

        // applyMarkRead:
        // 1) Resumed host (cumulative diskTurns=6, stale savedTurns=5, per-host turns=1):
        //    records cumulative diskTurns=6 and host token "aaaa1111:1".
        var unseen: Set<String> = ["s1", "s2", "s3", "s4"]
        var seenTurns: [String: Int] = ["s1": 5, "s2": 5, "s3": 5, "s4": 1]
        var dismissedMap: [String: String] = ["s2": "aaaa1111:1"]
        var stoppedAbsorbed: [String: Double] = [:]
        Unread.applyMarkRead(
            sessionID: "s1", diskTurns: 6, savedTurns: 5, liveHost: hostH1Turn1, rowTurns: 5,
            unseenIDs: &unseen, lastSeenTurns: &seenTurns,
            dismissedHostTokens: &dismissedMap, stoppedAbsorbed: &stoppedAbsorbed
        )
        #expect(!unseen.contains("s1"))
        #expect(seenTurns["s1"] == 6)
        #expect(dismissedMap["s1"] == "aaaa1111:1")

        // 2) Attached live host clears any prior dismissal token.
        Unread.applyMarkRead(
            sessionID: "s2", diskTurns: 5, savedTurns: 5, liveHost: hostH1Attached, rowTurns: 5,
            unseenIDs: &unseen, lastSeenTurns: &seenTurns,
            dismissedHostTokens: &dismissedMap, stoppedAbsorbed: &stoppedAbsorbed
        )
        #expect(!unseen.contains("s2"))
        #expect(dismissedMap["s2"] == nil)

        // 3) /tree rewind: diskTurns=3 while prior lastSeenTurns=5 and per-host turns=6 ->
        //    clamps lastSeenTurns to 3 so turn 4 still marks unread.
        let rewoundHost = HostStatus(
            hostID: "cccc3333", pid: 44, sessionID: "s3",
            state: "idle", title: "T", outcome: "done",
            turns: 6, unseen: true, updated: 700)
        Unread.applyMarkRead(
            sessionID: "s3", diskTurns: 3, savedTurns: 3, liveHost: rewoundHost, rowTurns: 3,
            unseenIDs: &unseen, lastSeenTurns: &seenTurns,
            dismissedHostTokens: &dismissedMap, stoppedAbsorbed: &stoppedAbsorbed
        )
        #expect(seenTurns["s3"] == 3)
        #expect(dismissedMap["s3"] == "cccc3333:6")

        // 4) Already-idle-stopped host (liveHost == nil, stoppedEntry present):
        //    absorbs stoppedEntry.updated directly without inserting into dismissedHostTokens.
        let stoppedS4 = HostStatus.StoppedUnseenEntry(hostID: "dddd4444", updated: 800.0, turns: 1)
        Unread.applyMarkRead(
            sessionID: "s4", diskTurns: 2, savedTurns: 2, liveHost: nil, stoppedEntry: stoppedS4, rowTurns: 2,
            unseenIDs: &unseen, lastSeenTurns: &seenTurns,
            dismissedHostTokens: &dismissedMap, stoppedAbsorbed: &stoppedAbsorbed
        )
        #expect(!unseen.contains("s4"))
        #expect(seenTurns["s4"] == 2)
        #expect(stoppedAbsorbed["s4"] == 800.0)
        #expect(dismissedMap["s4"] == nil)
    }
}

/// The history reload prunes sessions deleted outside the app; finding none must not publish.
extension UnreadTests {
    private final class PruneModel: ObservableObject {
        @Published var unseen: Set<String> = ["a", "b"]
        @Published var acknowledged: [String: String] = ["a": "1:failed"]
    }

    @Test func pruningGoneSessionsReturnsNilWhenNothingIsGone() {
        #expect(Unread.pruning(Set(["a", "b"]), gone: ["c"]) == nil)
        #expect(Unread.pruning(Set(["a", "b"]), gone: ["b", "c"]) == ["a"])
        #expect(Unread.pruning(["a": 1], gone: ["c"]) == nil)
        #expect(Unread.pruning(["a": 1, "b": 2], gone: ["b"]) == ["a": 1])
    }

    @Test func noOpPruneDoesNotPublish() {
        let model = PruneModel()
        var changes = 0
        let watch = model.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        let gone: Set<String> = ["deleted-elsewhere"]
        if let kept = Unread.pruning(model.unseen, gone: gone) { model.unseen = kept }
        if let kept = Unread.pruning(model.acknowledged, gone: gone) { model.acknowledged = kept }
        #expect(changes == 0)
        // What the reload did before: an in-place subtract publishes even when it removes nothing.
        model.unseen.subtract(gone)
        #expect(changes == 1)
        if let kept = Unread.pruning(model.unseen, gone: ["a"]) { model.unseen = kept }
        #expect(changes == 2)
        #expect(model.unseen == ["b"])
    }

    @Test func seedAcknowledgedFailuresCoversListedAndArchivedWithoutSuppressingActiveSessions() throws {
        func makeInfo(_ id: String, status: String, turns: Int = 2, archived: Bool = false) throws -> SessionInfo {
            let archivedPart = archived ? #","archived_at":"2026-12-01T00:00:00+00:00""# : ""
            let json = """
            {"id":"\(id)","workspace":"/tmp/p","updated":"2026-12-01T00:00:00+00:00","turns":\(turns),"status":"\(status)"\(archivedPart)}
            """
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }

        let listedFailed = try makeInfo("listed-failed", status: "failed", turns: 3)
        let listedCrashed = try makeInfo("listed-crashed", status: "running", turns: 1)
        let listedIdleHostCrashed = try makeInfo("idle-host-crashed", status: "running", turns: 4)
        let listedWorkingHost = try makeInfo("working-host", status: "running", turns: 2)
        let listedFailedWorkingHost = try makeInfo("failed-working-host", status: "failed", turns: 3)
        let listedPendingHost = try makeInfo("pending-host", status: "running", turns: 2)
        let listedCLIRunning = try makeInfo("cli-running", status: "running", turns: 2)
        let listedOK = try makeInfo("listed-ok", status: "complete", turns: 5)
        let archivedFailed = try makeInfo("archived-failed", status: "failed", turns: 2, archived: true)
        let archivedInterrupted = try makeInfo("archived-interrupted", status: "interrupted", turns: 6, archived: true)
        let archivedOK = try makeInfo("archived-ok", status: "complete", turns: 1, archived: true)

        let idleHost = HostStatus(
            hostID: "h1", pid: 10, sessionID: listedIdleHostCrashed.id, state: "idle",
            title: "Idle", outcome: "", turns: 0, unseen: false, updated: 100)
        let workingHost = HostStatus(
            hostID: "h2", pid: 11, sessionID: listedWorkingHost.id, state: "working",
            title: "Working", outcome: "", turns: 0, unseen: false, updated: 100)
        let workingOverFailedHost = HostStatus(
            hostID: "h3", pid: 12, sessionID: listedFailedWorkingHost.id, state: "working",
            title: "Retrying", outcome: "", turns: 0, unseen: false, updated: 100)

        let seeded = SidebarStatus.seedAcknowledgedFailures(
            listed: [
                listedFailed, listedCrashed, listedIdleHostCrashed,
                listedWorkingHost, listedFailedWorkingHost, listedPendingHost, listedCLIRunning, listedOK,
            ],
            archived: [archivedFailed, archivedInterrupted, archivedOK],
            hosted: [listedIdleHostCrashed.id, listedWorkingHost.id, listedFailedWorkingHost.id, listedPendingHost.id],
            hostStatuses: [
                listedIdleHostCrashed.id: idleHost,
                listedWorkingHost.id: workingHost,
                listedFailedWorkingHost.id: workingOverFailedHost,
            ],
            lockedRunning: [listedCLIRunning.id, listedIdleHostCrashed.id],
            existing: ["prior": "1:failed"])

        #expect(seeded["prior"] == "1:failed")
        #expect(seeded[listedFailed.id] == "3:failed")
        #expect(seeded[listedCrashed.id] == "1:running")
        #expect(seeded[listedIdleHostCrashed.id] == "4:running")
        #expect(seeded[archivedFailed.id] == "2:failed")
        #expect(seeded[archivedInterrupted.id] == "6:interrupted")
        // Active (including a working host whose disk status is still "failed") or healthy
        // sessions are never pre-acknowledged.
        #expect(seeded[listedWorkingHost.id] == nil)
        #expect(seeded[listedFailedWorkingHost.id] == nil)
        #expect(seeded[listedPendingHost.id] == nil)
        #expect(seeded[listedCLIRunning.id] == nil)
        #expect(seeded[listedOK.id] == nil)
        #expect(seeded[archivedOK.id] == nil)

        // Unarchiving an already-failed session resolves cleanly as acknowledged idle, not Needs You.
        let afterUnarchive = SidebarStatus.resolve(
            info: archivedFailed,
            acknowledgedToken: seeded[archivedFailed.id])
        #expect(afterUnarchive.activity == .idle)
        #expect(afterUnarchive.hasUnderlyingFailure && afterUnarchive.isFailureAcknowledged)

        // Upgrade path: existing installs with `failuresSeeded == true` and
        // `archivedFailuresSeeded == false` seed pre-existing archived failures once without
        // re-seeding newly failed listed sessions.
        let upgrade = SidebarStatus.applyFailureSeeding(
            listed: [listedFailed],
            archived: [archivedFailed, archivedInterrupted, archivedOK],
            failuresSeeded: true,
            archivedFailuresSeeded: false,
            existing: ["prior": "1:failed"])
        #expect(upgrade.failuresSeeded)
        #expect(upgrade.archivedFailuresSeeded)
        #expect(upgrade.acknowledged["prior"] == "1:failed")
        #expect(upgrade.acknowledged[listedFailed.id] == nil)
        #expect(upgrade.acknowledged[archivedFailed.id] == "2:failed")
        #expect(upgrade.acknowledged[archivedInterrupted.id] == "6:interrupted")
        #expect(upgrade.acknowledged[archivedOK.id] == nil)

        // Once both flags are true, subsequent loads are a no-op.
        let afterUpgrade = SidebarStatus.applyFailureSeeding(
            listed: [listedFailed],
            archived: [try makeInfo("new-archived-failed", status: "failed", turns: 1, archived: true)],
            failuresSeeded: upgrade.failuresSeeded,
            archivedFailuresSeeded: upgrade.archivedFailuresSeeded,
            existing: upgrade.acknowledged)
        #expect(afterUpgrade == upgrade)
    }
}

/// The shared stores behind unread and attention state.
extension UnreadTests {
    @Test func readStateSavesBeforeReportingAChange() throws {
        let suite = "PCodeReadStateStore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "PCodeWorkspaceUnseenSessions"
        let store = ReadStateStore(defaults: defaults)
        var calls: [String] = []
        store.sessionRead = { calls.append("read \($0)") }
        store.unseenChanged = { calls.append("saved \((defaults.stringArray(forKey: key) ?? []).sorted())") }
        var publishes = 0
        let watch = store.objectWillChange.sink { publishes += 1 }
        defer { watch.cancel() }

        store.responseUnseen("store-test-1")
        store.responseUnseen("store-test-1")
        #expect(publishes == 1)
        // An explicit mark publishes again, but nothing changed: no hook runs.
        store.markUnread("store-test-1")
        #expect(publishes == 2)
        #expect(calls == ["saved [\"store-test-1\"]"])
        #expect(ReadStateStore(defaults: defaults).unseenIDs == ["store-test-1"])

        calls = []
        store.markRead("store-test-1", savedTurns: 4, liveHost: nil)
        #expect(calls == ["read store-test-1", "saved []"])
        let reopened = ReadStateStore(defaults: defaults)
        #expect(reopened.unseenIDs.isEmpty)
        #expect(reopened.lastSeenTurns == ["store-test-1": 4])
    }

    @Test func readStateSharesWhatIsUnreadWithThePhone() throws {
        let suite = "PCodeReadStateStore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let url = folder.appendingPathComponent("app-unread.json")
        func shared() -> ReadStateStore.SharedUnread? { .read(url) }

        // Unread from before the app shared it.
        ReadStateStore(defaults: defaults).responseUnseen("b")
        let store = ReadStateStore(defaults: defaults, sharedUnread: url)
        // Not before the app knows what finished while it was closed.
        store.responseUnseen("c")
        #expect(shared() == nil)
        store.startSharing()
        #expect(shared()?.sessions == ["b", "c"])
        store.forgetUnread("c")
        #expect(shared()?.sessions == ["b"])
        store.responseUnseen("a")
        #expect(shared()?.sessions == ["a", "b"])
        store.forgetUnread("b")
        let last = shared()
        #expect(last?.sessions == ["a"])
        // A start that finds the same keeps its time: something may have finished since.
        ReadStateStore(defaults: defaults, sharedUnread: url).startSharing()
        #expect(shared() == last)
        // Tests and other builds of the app never write the real one.
        #expect(ReadStateStore.sharedUnreadURL() == nil)
        #expect(ReadStateStore.sharedUnreadURL(environment: [:], bundleIdentifier: "com.pcode.terminal.debug") == nil)
        #expect(ReadStateStore.sharedUnreadURL(environment: [:], bundleIdentifier: "com.pcode.terminal") != nil)
    }

    @Test func readStateAbsorbsMobileUnreadAndPublishesMobileApplied() throws {
        let suite = "PCodeReadStateMobile.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let appURL = folder.appendingPathComponent("app-unread.json")
        let mobileURL = folder.appendingPathComponent("mobile-unread.json")

        let mobile = ReadStateStore.MobileUnread(sessions: [
            "b": .init(unread: true, updated: 101, turns: 1),
            "a": .init(unread: false, updated: 100, turns: 2),
        ])
        try JSONEncoder().encode(mobile).write(to: mobileURL, options: .atomic)

        let store = ReadStateStore(defaults: defaults, sharedUnread: appURL)
        store.responseUnseen("a")
        let pending = store.pendingMobileMarks()
        #expect(pending.map(\.id) == ["a", "b"])

        // Staleness rules: read marks are skipped when a newer turn or unseen response arrived.
        let readMark = ReadStateStore.MobileUnread.Entry(unread: false, updated: 100, turns: 2)
        #expect(ReadStateStore.shouldApplyMobileMark(
            readMark, diskTurns: 2, savedTurns: 2, liveHost: nil, stoppedEntry: nil))
        #expect(!ReadStateStore.shouldApplyMobileMark(
            readMark, diskTurns: 3, savedTurns: 2, liveHost: nil, stoppedEntry: nil))
        #expect(!ReadStateStore.shouldApplyMobileMark(
            readMark, diskTurns: nil, savedTurns: 3, liveHost: nil, stoppedEntry: nil))
        let newerHost = HostStatus(
            hostID: "h1", pid: 1, sessionID: "a", state: "idle", title: "", outcome: "done",
            turns: 2, unseen: true, updated: 105)
        #expect(!ReadStateStore.shouldApplyMobileMark(
            readMark, diskTurns: 2, savedTurns: 2, liveHost: newerHost, stoppedEntry: nil))
        let newerStopped = HostStatus.StoppedUnseenEntry(hostID: "h1", updated: 105, turns: 2)
        #expect(!ReadStateStore.shouldApplyMobileMark(
            readMark, diskTurns: 2, savedTurns: 2, liveHost: nil, stoppedEntry: newerStopped))
        let unreadMark = ReadStateStore.MobileUnread.Entry(unread: true, updated: 101, turns: 1)
        // Unread marks apply unless a later turn was already read on this Mac.
        // Also verify diskTurns (rewound to 2) takes precedence over stale savedTurns (3).
        #expect(ReadStateStore.shouldApplyMobileMark(
            readMark, diskTurns: 2, savedTurns: 3, liveHost: nil, stoppedEntry: nil))
        #expect(ReadStateStore.shouldApplyMobileMark(
            unreadMark, diskTurns: 5, savedTurns: 5, liveHost: newerHost, stoppedEntry: newerStopped,
            lastSeenTurns: 1))
        #expect(!ReadStateStore.shouldApplyMobileMark(
            unreadMark, diskTurns: 5, savedTurns: 5, liveHost: newerHost, stoppedEntry: newerStopped,
            lastSeenTurns: 2))

        // Applying before startSharing batches into one publish with mobile_applied.
        store.batchMobileApply(101) {
            store.markRead("a", savedTurns: 2, liveHost: nil, rowTurns: 2)
            store.markUnread("b")
        }
        #expect(ReadStateStore.SharedUnread.read(appURL) == nil)
        #expect(store.mobileApplied == 101)
        #expect(store.pendingMobileMarks().isEmpty)

        store.startSharing()
        let first = try #require(ReadStateStore.SharedUnread.read(appURL))
        #expect(first.sessions == ["b"])
        #expect(first.mobileApplied == 101)

        // Restarting with the same state leaves app-unread.json untouched.
        let reloaded = ReadStateStore(defaults: defaults, sharedUnread: appURL)
        #expect(reloaded.mobileApplied == 101)
        #expect(reloaded.pendingMobileMarks().isEmpty)
        reloaded.startSharing()
        #expect(ReadStateStore.SharedUnread.read(appURL) == first)

        // Live mobile apply while sharing publishes the new mobile_applied even if unseenIDs didn't change.
        reloaded.batchMobileApply(102) {}
        let second = try #require(ReadStateStore.SharedUnread.read(appURL))
        #expect(second.sessions == ["b"])
        #expect(second.mobileApplied == 102)
    }

    @Test @MainActor func readStateWatchesMobileUnreadChanges() async throws {
        let suite = "PCodeReadStateWatch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let appURL = folder.appendingPathComponent("app-unread.json")
        let mobileURL = folder.appendingPathComponent("mobile-unread.json")

        let store = ReadStateStore(defaults: defaults, sharedUnread: appURL)
        var fired = false
        store.startWatchingMobileUnread { fired = true }

        // Even an immediate write (without waiting for watcher startup) is never lost.
        let mobile = ReadStateStore.MobileUnread(sessions: ["x": .init(unread: true, updated: 200, turns: 1)])
        try JSONEncoder().encode(mobile).write(to: mobileURL, options: .atomic)
        for _ in 0..<100 where !fired {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(fired)
    }

    @Test @MainActor func historyStoreSharesPinnedAndAbsorbsMobilePins() async throws {
        let suite = "PCodeHistoryPinned.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let appURL = folder.appendingPathComponent("app-pinned.json")
        let mobileURL = folder.appendingPathComponent("mobile-pinned.json")

        // Include one malformed entry to verify per-entry resilience.
        let raw = """
        {"sessions":{"b":{"pinned":true,"updated":201},"a":{"pinned":false,"updated":200},"bad":{"pinned":true,"updated":"nope"}}}
        """
        try Data(raw.utf8).write(to: mobileURL, options: .atomic)

        let store = HistoryStore(defaults: defaults, sharedPinned: appURL)
        store.setStarred(true, sessionID: "a")
        #expect(HistoryStore.SharedPinned.read(appURL) == nil)
        #expect(store.pendingMobilePins().map(\.id) == ["a", "b"])

        store.batchMobilePinApply(201) {
            store.setStarred(false, sessionID: "a")
            store.setStarred(true, sessionID: "b")
        }
        #expect(HistoryStore.SharedPinned.read(appURL) == nil)
        #expect(store.mobilePinnedApplied == 201)
        #expect(store.pendingMobilePins().isEmpty)

        store.startSharingPinned()
        let first = try #require(HistoryStore.SharedPinned.read(appURL))
        #expect(first.sessions == ["b"])
        #expect(first.mobileApplied == 201)

        // Restarting with the same state leaves app-pinned.json untouched.
        let reloaded = HistoryStore(defaults: defaults, sharedPinned: appURL)
        reloaded.startSharingPinned()
        #expect(HistoryStore.SharedPinned.read(appURL) == first)

        // Pinning on Mac updates app-pinned.json right away.
        reloaded.setStarred(true, sessionID: "c")
        #expect(HistoryStore.SharedPinned.read(appURL)?.sessions == ["b", "c"])

        // Drain initial check on pre-existing mobile-pinned.json, then verify a fresh write fires again.
        var fires = 0
        reloaded.startWatchingMobilePinned { fires += 1 }
        for _ in 0..<100 where fires == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let baseline = fires
        let nextMobile = HistoryStore.MobilePinned(sessions: ["c": .init(pinned: false, updated: 202)])
        try JSONEncoder().encode(nextMobile).write(to: mobileURL, options: .atomic)
        for _ in 0..<100 where fires == baseline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(fires > baseline)

        // Tests and other builds never write the real app-pinned.json.
        #expect(HistoryStore.sharedPinnedURL() == nil)
        #expect(HistoryStore.sharedPinnedURL(environment: [:], bundleIdentifier: "com.pcode.terminal.debug") == nil)
        #expect(HistoryStore.sharedPinnedURL(environment: [:], bundleIdentifier: "com.pcode.terminal") != nil)
    }

    @Test @MainActor func attentionReloadKeepsLiveFlagsAndDropsDismissedOnes() async throws {
        func flag(_ session: String, _ id: String) -> SessionAttention {
            SessionAttention(
                id: id, sessionID: session, kind: "question", message: "?", workspace: "", title: "",
                createdAt: "2026-12-05T19:40:00+00:00")
        }
        let store = SessionAttentionStore()
        let old = flag("store-test-old", "a"), live = flag("store-test-live", "b")
        store.merge(disk: [old.sessionID: old], scanGeneration: store.generation)
        #expect(store.bySession == [old.sessionID: old])

        // Both happen while a reload is reading the disk: its result must not undo them.
        let scan = store.generation
        store.receive(live)
        store.dismiss(old.sessionID)
        store.merge(disk: [old.sessionID: old], scanGeneration: scan)
        #expect(store.bySession == [live.sessionID: live])

        // Moments old, so a new turn does not clear it.
        store.turnStarted(live.sessionID, now: Date())
        #expect(store.event(for: live.sessionID) == live)
        // Later it does, but a question only once its file turns out to be gone.
        store.turnStarted(live.sessionID, now: Date().addingTimeInterval(5))
        #expect(store.event(for: live.sessionID) == live)
        for _ in 0..<200 where store.event(for: live.sessionID) != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.event(for: live.sessionID) == nil)
    }
}
