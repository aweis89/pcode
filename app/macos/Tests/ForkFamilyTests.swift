import Foundation
import SwiftUI
import Testing
@testable import Pcode

@Suite
struct ForkFamilyTests {
    private static func info(
        _ id: String, from parent: String? = nil, created: Int = 1, archived: Bool = false
    ) -> SessionInfo {
        let fork = parent.map { ",\"forked_from\":\"\($0)\"" } ?? ""
        let archive = archived ? ",\"archived_at\":\"2027-01-16T07:00:00+00:00\"" : ""
        let json = """
        {"id":"\(id)","workspace":"/tmp/proj","created":"2027-01-0\(created)T07:00:00+00:00",\
        "updated":"2027-01-15T07:00:00+00:00","title":"Title \(id)","turns":1\(fork)\(archive)}
        """
        // swiftlint:disable:next force_try
        return try! JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    private static func families(_ listed: [SessionInfo], archived: [SessionInfo] = []) -> ForkFamilies {
        ForkFamilies(SidebarRowFacts(
            historyByID: Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0) }),
            savedForks: SavedForks(listed: listed, archived: archived)))
    }

    private static func tree(_ family: ForkFamily?) -> [String]? {
        family?.members.map { String(repeating: ">", count: $0.layout.depth) + $0.id }
    }

    /// Whoever asks, it is the same tree: parents first, siblings oldest first.
    @Test func everyMemberSeesTheWholeFamily() {
        let families = Self.families([
            Self.info("late", from: "parent", created: 4), Self.info("other"),
            Self.info("early", from: "parent", created: 2), Self.info("parent"),
            Self.info("sub", from: "early", created: 3),
        ])
        for id in ["parent", "early", "sub", "late"] {
            #expect(Self.tree(families.family(of: id)) == ["parent", ">early", ">>sub", ">late"])
        }
        #expect(families.mark(for: "sub")?.parentTitle == "Title early")
        #expect(families.mark(for: "parent") == ForkMark(parentTitle: nil))
    }

    @Test func aSessionWithoutRelativesHasNone() {
        let families = Self.families([Self.info("a"), Self.info("orphan", from: "gone")])
        #expect(families.family(of: "a") == nil)
        #expect(families.mark(for: "a") == nil)
        // Its parent was deleted, and nothing else came from it.
        #expect(families.family(of: "orphan") == nil)
        #expect(families.mark(for: "orphan") == nil)
        #expect(families.family(of: nil) == nil)
    }

    @Test func aDeletedParentStillHoldsItsForksTogether() throws {
        let families = Self.families([Self.info("one", from: "gone"), Self.info("two", from: "gone", created: 2)])
        let family = try #require(families.family(of: "two"))
        #expect(Self.tree(family) == ["gone", ">one", ">two"])
        #expect(family.members[0].presence == .deleted)
        #expect(!family.members[0].canOpen)
        #expect(family.count == 2)
        #expect(families.mark(for: "two") == ForkMark(parentTitle: nil))
    }

    @Test func archivedRelativesAreListedAndSaySo() throws {
        let families = Self.families(
            [Self.info("fork", from: "old")], archived: [Self.info("old", archived: true), Self.info("else", archived: true)])
        let family = try #require(families.family(of: "fork"))
        #expect(Self.tree(family) == ["old", ">fork"])
        #expect(family.members[0].status == "Archived")
        #expect(!family.members[0].canOpen)
    }

    /// Forks often share a title, so the age is what tells the latest one apart.
    @Test func finishedForksSayWhenTheyLastResponded() throws {
        func host(_ id: String, _ state: String, waiting: Bool = false) -> HostStatus {
            HostStatus(
                hostID: "h-\(id)", pid: 1, sessionID: id, state: state, title: "", outcome: "", turns: 1,
                unseen: false, updated: 0, waitingForUser: waiting)
        }
        let listed = [Self.info("parent")] + ["working", "asking", "flagged"].enumerated().map {
            Self.info($1, from: "parent", created: $0 + 2)
        }
        let archived = Self.info("old", from: "parent", created: 5, archived: true)
        var facts = SidebarRowFacts(
            historyByID: Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0) }),
            hosts: ["working": host("working", "working"), "asking": host("asking", "working", waiting: true)],
            attention: ["flagged": SessionAttention(id: "q", sessionID: "flagged", kind: "question", message: "Ready?")],
            savedForks: SavedForks(listed: listed, archived: [archived]))
        facts.doneAfterDays = 3
        let families = ForkFamilies(facts)
        // Quiet for long enough to be done.
        let now = try #require(archived.updatedDate).addingTimeInterval(20 * 86_400)
        let family = try #require(families.family(of: "parent", now: now))
        // A turn under way has no response to date yet.
        #expect(family.members.map { "\($0.id): \($0.detail(now: now) ?? "")" } == [
            "parent: Done · 2w", "working: Running", "asking: Needs You", "flagged: Needs You · 2w", "old: Archived · 2w",
        ])
        let recent = try #require(families.family(of: "parent", now: now.addingTimeInterval(-20 * 86_400 + 7200)))
        #expect(recent.members[0].detail(now: now.addingTimeInterval(-20 * 86_400 + 7200)) == "2h")
    }

    @Test func sessionsForkedInALoopAreAllListedOnce() throws {
        let sessions = [Self.info("a", from: "b"), Self.info("b", from: "a"), Self.info("tail", from: "b")]
        let first = try #require(Self.tree(Self.families(sessions).family(of: "tail")))
        #expect(Set(first.map { $0.replacingOccurrences(of: ">", with: "") }) == ["a", "b", "tail"])
        #expect(first.count == 3)
        #expect(Self.tree(Self.families(sessions.reversed()).family(of: "a")) == first)
    }

    /// The button's dot is about the others: the session itself is on screen.
    @Test func theDotIsForTheRestOfTheFamily() throws {
        var family = try #require(Self.families([Self.info("parent"), Self.info("fork", from: "parent")]).family(of: "fork"))
        #expect(family.activity(besides: "fork") == .idle)
        var members = family.members
        members[1].activity = .running
        family = ForkFamily(members: members)
        #expect(family.activity(besides: "fork") == .idle)
        #expect(family.activity(besides: "parent") == .running)
        members[0].activity = .failed
        #expect(ForkFamily(members: members).activity(besides: "fork") == .waiting)
    }

    /// Sections and time order say where a row goes, never its relatives.
    @Test func flatListsKeepTheirOwnOrder() {
        func saved(_ id: String, from parent: String? = nil, minute: Int) -> SessionInfo {
            let fork = parent.map { ",\"forked_from\":\"\($0)\"" } ?? ""
            let json = """
            {"id":"\(id)","workspace":"/tmp/proj","updated":"2027-01-15T07:0\(minute):00+00:00","title":"\(id)","turns":1\(fork)}
            """
            // swiftlint:disable:next force_try
            return try! JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }
        let sessions = [saved("fork", from: "parent", minute: 3), saved("other", minute: 2), saved("parent", minute: 1)]
        let facts = SidebarRowFacts(historyByID: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) }))
        let group = ProjectGroup(path: "/tmp/proj", openPanes: [], recentSessions: sessions)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for sections in [
            SidebarRowList.todoSections([group], facts: facts, now: now),
            SidebarRowList.flatSections([group], facts: facts, sticky: nil),
        ] {
            #expect(sections.flatMap { $0.entries.map(\.row.sessionID) } == ["fork", "other", "parent"])
        }
        // Done has the last one marked first, however long ago it was used.
        var done = facts
        for (id, ago) in ["fork": 30.0, "other": 20, "parent": 10] {
            done.doneMarks[id] = DoneMark(done: true, at: now.addingTimeInterval(-ago), turns: 1)
        }
        let last = SidebarRowList.todoSections([group], facts: done, now: now).last
        #expect(last?.kind == .done && last?.entries.map(\.row.sessionID) == ["parent", "other", "fork"])
    }
}

/// Where Peek goes for a row of the fork tree.
@Suite
struct PeekClearingTests {
    private static let area = CGRect(x: 250, y: 33, width: 1180, height: 860)

    private static func side(cardAt x: CGFloat, in area: CGRect = area) -> PeekClearing.Side {
        PeekClearing(CGRect(x: x, y: 31, width: 340, height: 160), in: area).side
    }

    @Test func peekGoesWhereTheTreeLeavesItRoom() {
        #expect(Self.side(cardAt: 620) == .right)
        #expect(Self.side(cardAt: 176) == .right)
        #expect(Self.side(cardAt: 900) == .left)
        #expect(Self.side(cardAt: 400, in: CGRect(x: 250, y: 33, width: 600, height: 860)) == .below)
    }

    @Test func peekNeverMeetsTheTree() {
        for area in [Self.area, CGRect(x: 0, y: 33, width: 600, height: 860)] {
            for x in stride(from: CGFloat(0), through: 1100, by: 50) {
                let tree = CGRect(x: x, y: 31, width: 340, height: 160)
                let peek = PeekClearing(tree, in: area).card(in: area)
                #expect(!peek.intersects(tree))
                #expect(peek.width >= PeekOverlay.minimumCardWidth)
            }
        }
    }

    /// Peek goes with the tree it was hovered in, unless the pointer has gone on to it.
    @MainActor @Test func closingTheTreeClosesPeekUnlessItIsInUse() {
        for inUse in [true, false] {
            let peek = PeekController()
            var clock: TimeInterval = 100
            var scheduled: [DispatchWorkItem] = []
            peek.now = { clock }
            peek.pointerLocation = { CGPoint(x: 10, y: 10) }
            peek.scheduleAfter = { delay, work in clock += delay; scheduled.append(work) }
            peek.area = Self.area
            let target = PeekTarget(
                sessionID: "a", title: "A", subtitle: nil, directory: "/tmp", turnsHint: nil, updatedDate: nil,
                isOpen: false, paneID: nil, info: nil)
            peek.rowHoverChanged(target, hovering: true, in: .card(CGRect(x: 620, y: 31, width: 340, height: 160)))
            while !scheduled.isEmpty, peek.target == nil { scheduled.removeFirst().perform() }
            #expect(peek.target == target)
            #expect(peek.clearing?.side == .right)
            if inUse { peek.overlayHoverChanged(true) }
            peek.rowsClosed()
            #expect((peek.target != nil) == inUse)
            // From the sidebar it is back in its usual place.
            peek.peekFromMenu(target)
            #expect(peek.clearing == nil)
            peek.dismiss()
        }
    }

    @Test func peekLeavesASplitInspectorClearWhereItCan() {
        let tree = CGRect(x: 260, y: 31, width: 340, height: 160)
        let clear = PeekClearing(tree, in: Self.area, trailingReserve: 360)
        #expect(clear.side == .right)
        #expect(clear.card(in: Self.area).maxX <= Self.area.maxX - 360)
        let short = CGRect(x: 0, y: 33, width: 600, height: 420)
        #expect(PeekClearing(CGRect(x: 50, y: 31, width: 340, height: 380), in: short).card(in: short).height >= 240)
    }

    /// With the tree open, a sidebar row the pointer crosses doesn't open Peek beneath it.
    @MainActor @Test func rowsUnderTheTreeDoNotOpenPeek() {
        let peek = PeekController()
        var scheduled = 0
        peek.scheduleAfter = { _, _ in scheduled += 1 }
        peek.setCard(.forks, isOpen: true)
        let target = PeekTarget(
            sessionID: "a", title: "A", subtitle: nil, directory: "/tmp", turnsHint: nil, updatedDate: nil,
            isOpen: false, paneID: nil, info: nil)
        peek.rowHoverChanged(target, hovering: true)
        #expect(scheduled == 0)
        peek.setCard(.forks, isOpen: false)
        peek.rowHoverChanged(target, hovering: true)
        #expect(scheduled > 0)
        peek.dismiss()
    }

    /// Leaving the tree beside Peek closes Peek once the pointer moves. A row's exit under a
    /// still pointer is the list changing.
    @MainActor @Test func leavingTheTreeBesidePeekClosesIt() {
        let peek = PeekController()
        var clock: TimeInterval = 100
        var point = CGPoint(x: 100, y: 600)
        var scheduled: [DispatchWorkItem] = []
        func run(_ limit: Int = 200, until done: () -> Bool) {
            for _ in 0..<limit where !done() && !scheduled.isEmpty { scheduled.removeFirst().perform() }
        }
        peek.now = { clock }
        peek.pointerLocation = { point }
        peek.scheduleAfter = { delay, work in clock += delay; scheduled.append(work) }
        let target = PeekTarget(
            sessionID: "a", title: "A", subtitle: nil, directory: "/tmp", turnsHint: nil, updatedDate: nil,
            isOpen: false, paneID: nil, info: nil)
        peek.rowHoverChanged(target, hovering: true, in: .besidePeek)
        run { peek.target != nil }
        #expect(peek.target == target)
        clock += 1
        peek.notePointerMoved()
        peek.rowHoverChanged(target, hovering: false, in: .besidePeek)
        run(20) { peek.target == nil }
        #expect(peek.target == target)
        point.y -= 200
        run { peek.target == nil }
        #expect(peek.target == nil)
    }

    /// The card stays open while the pointer heads for it, whichever side it is on.
    @Test func headingForPeekIsRightwardWhereverItIs() {
        #expect(PeekClearing.Side.right.towardPeek(dx: 9, dy: 1).dx == 9)
        #expect(PeekClearing.Side.left.towardPeek(dx: -9, dy: 1).dx == 9)
        #expect(PeekClearing.Side.below.towardPeek(dx: 1, dy: -9).dx == 9)
    }
}
