import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

@Suite
struct PCodeUnreadTests {
    @Test func keyPrefersSessionIDOverPaneID() {
        let paneID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        #expect(PCodeUnread.key(sessionID: "abc", paneID: paneID) == "s:abc")
        #expect(PCodeUnread.key(sessionID: "", paneID: paneID) == "p:\(paneID.uuidString)")
        #expect(PCodeUnread.key(sessionID: nil, paneID: paneID) == "p:\(paneID.uuidString)")
        #expect(PCodeUnread.key(sessionID: nil, paneID: nil) == "")
    }

    @Test func filterOrderSortsOldestFinishedFirstAndKeepsSticky() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 3000)
        let candidates = [
            PCodeUnreadCandidate(key: "s:newest", finishedAt: t3, unread: true),
            PCodeUnreadCandidate(key: "s:read-sticky", finishedAt: t2, unread: false),
            PCodeUnreadCandidate(key: "s:read-other", finishedAt: t1, unread: false),
            PCodeUnreadCandidate(key: "s:oldest", finishedAt: t1, unread: true),
            PCodeUnreadCandidate(key: "s:nodate", finishedAt: nil, unread: true),
        ]
        #expect(
            PCodeUnread.filterOrder(candidates, sticky: "s:read-sticky")
                == ["s:oldest", "s:read-sticky", "s:newest", "s:nodate"]
        )
        // Without sticky, read rows are excluded.
        #expect(
            PCodeUnread.filterOrder(candidates, sticky: nil)
                == ["s:oldest", "s:newest", "s:nodate"]
        )
    }

    @Test func filterOrderDeduplicatesAndPreservesOrderOnTies() {
        let t = Date(timeIntervalSince1970: 1000)
        let candidates = [
            PCodeUnreadCandidate(key: "s:a", finishedAt: t, unread: true),
            PCodeUnreadCandidate(key: "s:b", finishedAt: t, unread: true),
            PCodeUnreadCandidate(key: "s:a", finishedAt: t, unread: true),
        ]
        #expect(PCodeUnread.filterOrder(candidates) == ["s:a", "s:b"])
    }

    @Test func stickyTracksOnlyShownSelection() {
        #expect(PCodeUnread.sticky(afterSelecting: "s:a", shown: ["s:a", "s:b"]) == "s:a")
        #expect(PCodeUnread.sticky(afterSelecting: "s:c", shown: ["s:a", "s:b"]) == nil)
        #expect(PCodeUnread.sticky(afterSelecting: nil, shown: ["s:a"]) == nil)
    }

    @Test func neighbourWrapsForwardAndBackward() {
        let order = ["s:1", "s:2", "s:3", "s:4"]
        let unread: Set<String> = ["s:2", "s:4"]

        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: "s:1", forward: true) == "s:2")
        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: "s:2", forward: true) == "s:4")
        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: "s:4", forward: true) == "s:2")

        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: "s:4", forward: false) == "s:2")
        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: "s:2", forward: false) == "s:4")
        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: "s:1", forward: false) == "s:4")

        // When current is the only unread row, returns nil.
        #expect(PCodeUnread.neighbour(in: order, unread: ["s:2"], current: "s:2", forward: true) == nil)
        // When current is missing from order, picks first (forward) or last (backward).
        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: nil, forward: true) == "s:2")
        #expect(PCodeUnread.neighbour(in: order, unread: unread, current: nil, forward: false) == "s:4")
    }

    @Test func dwellAndFinishedResponseRules() {
        let start = Date(timeIntervalSince1970: 500)
        #expect(!PCodeUnread.dwellElapsed(viewedSince: nil, now: start))
        #expect(!PCodeUnread.dwellElapsed(viewedSince: start, now: start.addingTimeInterval(0.5)))
        #expect(PCodeUnread.dwellElapsed(viewedSince: start, now: start.addingTimeInterval(1.0)))

        #expect(PCodeUnread.finishedResponseStaysRead(viewed: true, alreadyUnread: false))
        #expect(!PCodeUnread.finishedResponseStaysRead(viewed: true, alreadyUnread: true))
        #expect(!PCodeUnread.finishedResponseStaysRead(viewed: false, alreadyUnread: false))
    }

    @Test func badgeLabelAndCountDescription() {
        #expect(PCodeUnread.badgeLabel(0) == nil)
        #expect(PCodeUnread.badgeLabel(-1) == nil)
        #expect(PCodeUnread.badgeLabel(3) == "3")
        #expect(PCodeUnread.badgeLabel(99) == "99")
        #expect(PCodeUnread.badgeLabel(100) == "99+")

        #expect(PCodeUnread.countDescription(0) == "No unread sessions")
        #expect(PCodeUnread.countDescription(1) == "1 unread session")
        #expect(PCodeUnread.countDescription(4) == "4 unread sessions")
    }

    @Test func newDividerPositionRoundTripAndFirstNewIndex() {
        let pos = PCodeNewDivider.Position(prompts: 2, complete: true)
        #expect(pos.encoded == "2:1")
        #expect(PCodeNewDivider.Position(encoded: "2:1") == pos)
        #expect(PCodeNewDivider.Position(encoded: "0:0") == PCodeNewDivider.Position(prompts: 0, complete: false))
        #expect(PCodeNewDivider.Position(encoded: "bad") == nil)
        #expect(PCodeNewDivider.Position(encoded: "-1:1") == nil)

        // Rows: [prompt0, resp0, prompt1, resp1, prompt2, resp2]
        let isPrompt = [true, false, true, false, true, false]
        // Seen 2 completed prompts -> next prompt is index 4.
        #expect(PCodeNewDivider.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 2, complete: true)) == 4)
        // Seen 3 completed prompts -> nothing new.
        #expect(PCodeNewDivider.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 3, complete: true)) == nil)
        // Seen 2 prompts mid-turn -> response starts at index 3.
        #expect(PCodeNewDivider.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 2, complete: false)) == 3)
        // Seen 0 prompts -> nil.
        #expect(PCodeNewDivider.firstNewIndex(isPrompt: isPrompt, seen: .init(prompts: 0, complete: true)) == nil)
    }

    @Test func newDividerShouldScrollOnlyWhenNewContentOverflowsViewport() {
        #expect(!PCodeNewDivider.shouldScrollToDivider(dividerY: 800, contentHeight: 1000, viewportHeight: 500))
        #expect(PCodeNewDivider.shouldScrollToDivider(dividerY: 200, contentHeight: 1000, viewportHeight: 500))
        #expect(!PCodeNewDivider.shouldScrollToDivider(dividerY: 0, contentHeight: 1000, viewportHeight: 0))
    }

    @Test func reconcileTurnCountsSeedsFirstLaunchAndDetectsTurnsAcrossRestarts() {
        // First launch: seeds existing sessions and stale stopped-host files without flooding
        // unread, while preserving currentUnseen.
        let seeded = PCodeUnread.reconcileTurnCounts(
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
        let afterRestart = PCodeUnread.reconcileTurnCounts(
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
        let afterMarkingRead = PCodeUnread.reconcileTurnCounts(
            sessions: [("s1", 4), ("s2", 2), ("s4", 2)],
            lastSeenTurns: afterReadS2,
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil,
            stoppedUnseen: ["s3": 100.0],
            stoppedAbsorbed: seeded.stoppedAbsorbed)
        #expect(afterMarkingRead.newlyUnseen == ["s1"])

        // Rewind or `/tree` branch switch lowering turns clamps the baseline so later turns still mark unread.
        let rewound = PCodeUnread.reconcileTurnCounts(
            sessions: [("s1", 1)],
            lastSeenTurns: ["s1": 4],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: nil)
        #expect(rewound.newlyUnseen.isEmpty)
        #expect(rewound.lastSeenTurns["s1"] == 1)

        // If the user is actively viewing s1 (and it wasn't already unread), its turn count advances cleanly.
        let viewed = PCodeUnread.reconcileTurnCounts(
            sessions: [("s1", 4)],
            lastSeenTurns: ["s1": 3],
            seeded: true,
            currentUnseen: [],
            viewedSessionID: "s1")
        #expect(viewed.newlyUnseen.isEmpty)
        #expect(viewed.lastSeenTurns["s1"] == 4)
    }
}
