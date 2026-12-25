import Foundation
import Testing
@testable import Pcode

@Suite
struct SidebarForkFamiliesTests {
    private typealias Row = SidebarRowList.FolderRow

    private static func info(_ id: String, from parent: String? = nil) -> SessionInfo {
        let fork = parent.map { ",\"forked_from\":\"\($0)\"" } ?? ""
        let json = """
        {"id":"\(id)","workspace":"/tmp/proj","updated":"2027-01-15T07:00:00+00:00","title":"Title \(id)","turns":1\(fork)}
        """
        // swiftlint:disable:next force_try
        return try! JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    private static func row(_ id: String, from parent: String? = nil, project: String = "~/proj") -> Row {
        (row: .recent(info(id, from: parent)), folder: "proj", folderPath: project)
    }

    private static func facts(_ infos: [SessionInfo] = []) -> SidebarRowFacts {
        SidebarRowFacts(historyByID: Dictionary(uniqueKeysWithValues: infos.map { ($0.id, $0) }))
    }

    private static func layout(_ rows: [Row], known: [SessionInfo] = []) -> [String] {
        SidebarForkFamilies([(.todo, rows)], facts: facts(known)).nested(rows).map { item in
            String(repeating: ">", count: item.nesting?.depth ?? 0) + (item.entry.row.sessionID ?? "")
        }
    }

    @Test func familyStandsWhereItsFirstMemberWouldWithForksUnderTheParent() {
        #expect(Self.layout([
            Self.row("a"), Self.row("fork2", from: "parent"), Self.row("b"),
            Self.row("parent"), Self.row("fork1", from: "parent"), Self.row("sub", from: "fork1"), Self.row("c"),
        ]) == ["a", "parent", ">fork2", ">fork1", ">>sub", "b", "c"])
    }

    @Test func rowsWithoutForksKeepTheirOrder() {
        let rows = [Self.row("a"), Self.row("b"), Self.row("c")]
        #expect(Self.layout(rows) == ["a", "b", "c"])
        #expect(SidebarForkFamilies([(.todo, rows)], facts: Self.facts()).link(for: rows[0].row) == nil)
    }

    /// The parent may be done, or archived and so unknown: its forks still belong together.
    @Test func siblingsOfAnAbsentParentStaySideBySide() {
        #expect(Self.layout([
            Self.row("one", from: "gone"), Self.row("other"), Self.row("two", from: "gone"),
        ]) == ["one", "two", "other"])
    }

    @Test func aForkNestsUnderItsNearestAncestorInTheSection() {
        #expect(Self.layout(
            [Self.row("grandchild", from: "child"), Self.row("other"), Self.row("parent")],
            known: [Self.info("child", from: "parent")]
        ) == ["parent", ">grandchild", "other"])
    }

    @Test func aForkInAnotherProjectIsNotNested() {
        #expect(Self.layout([Self.row("parent"), Self.row("fork", from: "parent", project: "~/else")])
            == ["parent", "fork"])
    }

    @Test func sessionsForkedInALoopAreAllListed() {
        let ids = Self.layout([Self.row("a", from: "b"), Self.row("b", from: "a"), Self.row("tail", from: "b")])
        #expect(Set(ids.map { $0.replacingOccurrences(of: ">", with: "") }) == ["a", "b", "tail"])
        #expect(ids.count == 3)
        let rows = [Self.row("a", from: "b"), Self.row("b", from: "a"), Self.row("tail", from: "b")]
        // Same order however they arrive: stepping between sessions follows what is drawn.
        #expect(Self.layout(rows.reversed()) == ids)
        let link = SidebarForkFamilies([(.todo, rows)], facts: Self.facts()).link(for: rows[0].row)
        #expect(link?.family.count == 3)
    }

    @Test func relativesInOtherSectionsLinkBothWays() throws {
        let parent = Self.row("parent"), near = Self.row("near", from: "parent")
        let running = Self.row("running", from: "near"), done = Self.row("done", from: "parent")
        let families = SidebarForkFamilies(
            [(.todo, [parent, near]), (.running, [running]), (.done, [done])],
            facts: Self.facts(), selectedKey: running.row.key)

        let parentLink = try #require(families.link(for: parent.row))
        #expect(parentLink.parent == nil)
        // The running fork is counted by the row it came from, and a finished one by none.
        #expect(parentLink.forks.isEmpty)
        #expect(parentLink.isRelatedToSelection)
        #expect(parentLink.family.map(\.id) == ["parent", "near", "running", "done"])
        #expect(parentLink.family.map(\.depth) == [0, 1, 2, 1])
        #expect(parentLink.family.map(\.status) == ["To Do", "To Do", "Running", "Done"])

        let nearLink = try #require(families.link(for: near.row))
        #expect(nearLink.parent?.id == "parent")
        #expect(nearLink.forks.map(\.id) == ["running"])

        let runningLink = try #require(families.link(for: running.row))
        #expect(runningLink.parent?.title == "Title near")
        #expect(!runningLink.isRelatedToSelection)
        #expect(families.link(for: done.row)?.parent?.id == "parent")
    }

    /// C is forked from P, P from G. With P elsewhere, C sits under G but still names P.
    @Test func aForkUnderItsGrandparentStillNamesItsParent() {
        let top = Self.row("g"), middle = Self.row("p", from: "g"), low = Self.row("c", from: "p")
        let families = SidebarForkFamilies([(.todo, [top, low]), (.running, [middle])], facts: Self.facts())
        #expect(families.nested([top, low]).map { $0.nesting?.depth } == [0, 1])
        #expect(families.link(for: low.row)?.parent?.id == "p")
        #expect(families.link(for: top.row)?.forks.map(\.id) == ["p"])
        #expect(families.link(for: middle.row)?.forks.map(\.id) == ["c"])
    }

    /// Next Unread and Quick Keys walk the sections; the view nests what it draws of them again.
    @Test func sectionsListForksInTheOrderDrawn() throws {
        let rows = [Self.row("fork", from: "parent"), Self.row("other"), Self.row("parent")]
        let infos = rows.compactMap { row -> SessionInfo? in
            if case .recent(let info) = row.row { return info }
            return nil
        }
        let group = ProjectGroup(path: "/tmp/proj", openPanes: [], recentSessions: infos)
        let now = try #require(infos.first?.updatedDate)
        for sections in [
            SidebarRowList.todoSections([group], facts: Self.facts(), sticky: nil, heldKey: nil, now: now),
            SidebarRowList.flatSections([group], facts: Self.facts(), sticky: nil),
        ] {
            let section = try #require(sections.first { !$0.entries.isEmpty })
            #expect(section.entries.map(\.row.sessionID) == ["parent", "fork", "other"])
            let families = SidebarForkFamilies([(section.kind, section.entries)], facts: Self.facts())
            #expect(families.nested(section.entries).map(\.entry.row.key) == section.entries.map(\.row.key))
        }
    }

    /// The mark is for relatives the list doesn't draw with the row; the card for all of them.
    @Test func onlyRowsWithRelativesElsewhereAreMarked() throws {
        let parent = Self.row("parent"), near = Self.row("near", from: "parent")
        let running = Self.row("running", from: "parent"), done = Self.row("done", from: "near")
        let families = SidebarForkFamilies(
            [(.todo, [parent, near]), (.running, [running]), (.done, [done])], facts: Self.facts())
        let marked = [parent, near, running, done].map { families.link(for: $0.row)?.isApart }
        #expect(marked == [true, false, true, true])
        #expect(families.link(for: near.row)?.isSplit == true)
        let link = try #require(families.link(forSession: "parent"))
        #expect(link.others.map(\.id) == ["near", "done", "running"])
        #expect(link.outline.contains("    Title running · Running"))

        let together = SidebarForkFamilies([(.todo, [parent, near])], facts: Self.facts()).link(for: parent.row)
        #expect(together?.isApart == false && together?.isSplit == false)
        // Recent never draws a tree.
        let recent = SidebarForkFamilies([(nil, [parent, near])], facts: Self.facts()).link(for: near.row)
        #expect(recent?.isApart == true && recent?.isSplit == true)
        // Another project's fork isn't nested either.
        let far = Self.row("far", from: "parent", project: "~/else")
        let across = SidebarForkFamilies([(.todo, [parent, far])], facts: Self.facts())
        #expect(across.link(for: far.row)?.isApart == true)
        #expect(across.link(for: parent.row)?.isApart == true)
        #expect(across.link(for: parent.row)?.forks.map(\.id) == ["far"])
    }

    @Test @MainActor func onlyTheRowThatLitTheFamilyPutsItOut() async throws {
        let spotlight = ForkSpotlight()
        spotlight.show(["b"], from: "a")
        spotlight.show(["a"], from: "b")
        spotlight.hide(from: "a")
        try await Task.sleep(for: .seconds(ForkSpotlight.dwell * 3))
        #expect(spotlight.sessionIDs == ["a"])
        spotlight.hide(from: "b")
        #expect(spotlight.sessionIDs.isEmpty)
        // A row that leaves during its dwell must not light anything afterwards.
        spotlight.show(["b"], from: "a")
        spotlight.clear()
        try await Task.sleep(for: .seconds(ForkSpotlight.dwell * 3))
        #expect(spotlight.sessionIDs.isEmpty)
    }

    @Test @MainActor func aLinkRevealsOnlyTheSessionItOpened() {
        let list = SidebarStore(history: HistoryStore(), readState: ReadStateStore())
        list.revealWhenSelected("fork")
        #expect(list.revealSelectionSignal == 0)
        list.didSelect("fork")
        #expect(list.revealSelectionSignal == 1)
        list.didSelect("fork")
        #expect(list.revealSelectionSignal == 1)
        // Another session was chosen before the link's opened.
        list.revealWhenSelected("fork")
        list.didSelect("other")
        list.didSelect("fork")
        #expect(list.revealSelectionSignal == 1)
    }

    @Test func aParentThatIsNotListedIsStillNamed() {
        let fork = Self.row("fork", from: "old")
        let link = SidebarForkFamilies([(.todo, [fork])], facts: Self.facts([Self.info("old")])).link(for: fork.row)
        #expect(link?.parent?.title == "Title old")
        // An archived one can't be opened from here, so it isn't offered.
        #expect(SidebarForkFamilies([(.todo, [fork])], facts: Self.facts()).link(for: fork.row) == nil)
    }

    @Test func recentLinksForksWithoutMovingThem() {
        let fork = Self.row("fork", from: "parent"), parent = Self.row("parent")
        let families = SidebarForkFamilies([(nil, [fork, parent])], facts: Self.facts())
        #expect(families.link(for: fork.row)?.parent?.id == "parent")
        #expect(families.link(for: parent.row)?.forks.map(\.id) == ["fork"])
    }
}
