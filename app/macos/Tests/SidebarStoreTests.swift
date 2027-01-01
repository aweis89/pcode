import AppKit
import Combine
import SwiftUI
import Testing
@testable import Pcode

/// `SidebarStore` and the views that watch it instead of the whole workspace: what
/// they draw must follow every input, and nothing else should make them work.
@Suite(.serialized)
@MainActor
struct SidebarStoreTests {
    /// A window on its own Space with saved sessions in two projects and two open panes.
    @MainActor
    private final class Fixture {
        let workspace: Workspace
        let panes: [SessionPane]
        let root = Paths.normalize("/tmp/sidebar-store-\(UUID())")
        let ids = (0..<3).map { "\($0)-\(UUID().uuidString.lowercased())" }
        private let saved: [String: Any?]
        private static let keys = [
            "PCodeWorkspaceSidebarLayoutMode", "PCodeWorkspaceSidebarSortMode", "PCodeWorkspaceCollapsedFolders",
        ]

        var list: SidebarStore { workspace.sidebarList }
        var one: String { root + "/one" }
        var two: String { root + "/two" }

        init(mode: SidebarGroupMode) throws {
            let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
            saved = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
            workspace = Workspace(ghostty: ghostty)
            let root = root
            panes = (0..<2).map { index in
                let session = ComposerSession(
                    directory: root + "/one", resumeSessionID: nil, launchHostID: "cafe000\(index)",
                    existingHostID: "cafe000\(index)")
                return SessionPane(
                    composer: session, directory: root + "/one", projectPath: root + "/one",
                    sessionID: "pane\(index)-\(UUID())")
            }
            workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
            workspace.updateProjectScope(.explicit([one, two]), in: workspace.activeSpaceID)
            list.groupMode = mode
            workspace.resources.panes = panes
            workspace.resources.sessionHistory.allHistory = try [
                SessionSearchTests.info(ids[0], name: "First saved", workspace: one),
                SessionSearchTests.info(ids[1], name: "Second saved", workspace: two),
                SessionSearchTests.info(ids[2], name: "Third saved", workspace: two),
            ]
            workspace.resources.sessionHistory.publish()
        }

        func tearDown() {
            for id in ids {
                workspace.resources.readState.forgetUnread(id)
                workspace.resources.sessionHistory.setStarred(false, sessionID: id)
            }
            workspace.resources.sessionHistory.forgetDone(Set(ids))
            for pane in panes {
                pane.composer.stop()
            }
            for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
        }

        /// The sidebar as the app hosts it, in a window that is never shown.
        func mount() -> NSWindow {
            let hosting = NSHostingView(rootView: SidebarView(
                workspace: workspace, folderDrag: SidebarFolderDragState(), spaceEditor: .constant(nil),
                onEditProjectSettings: { _ in }
            ).environment(\.colorScheme, .light))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 300, height: 700), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            return window
        }
    }

    private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(700))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func picture(of window: NSWindow) throws -> Data {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try #require(rep.tiffRepresentation)
    }

    /// Each change is made to a sidebar already on screen, which must then look like one
    /// opened afterwards.
    @Test(arguments: SidebarGroupMode.allCases)
    func theMountedSidebarFollowsEveryInput(mode: SidebarGroupMode) async throws {
        let fixture = try Fixture(mode: mode)
        let (workspace, list) = (fixture.workspace, fixture.list)
        let resources = workspace.resources
        let window = fixture.mount()
        defer {
            window.contentView = nil
            fixture.tearDown()
        }
        try await settle(window)
        var last = try picture(of: window)
        func follows(_ what: String, _ change: () -> Void) async throws {
            change()
            let fresh = fixture.mount()
            defer { fresh.contentView = nil }
            // Rows animate into place; well short of the age clock, which redraws them all.
            let deadline = ContinuousClock.now + .seconds(4)
            var shown = last
            var matches = false
            while !matches, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                shown = try picture(of: window)
                matches = try shown != last && picture(of: fresh) == shown
            }
            #expect(shown != last, "\(what) changed nothing")
            #expect(matches, "\(what) left the sidebar stale")
            last = shown
        }
        try await follows("selecting") { workspace.selected = fixture.panes[0].id }
        try await follows("selecting another") { workspace.selected = fixture.panes[1].id }
        try await follows("an unread reply") { resources.readState.markUnread(fixture.ids[1]) }
        try await follows("pinning") { workspace.setStarred(true, sessionID: fixture.ids[0]) }
        try await follows("closing a pane") { resources.panes = [fixture.panes[1]] }
        try await follows("filtering by project") { list.setProjectFilter([fixture.two]) }
        try await follows("clearing the filter") { list.setProjectFilter([]) }
        try await follows("unread only") { list.unreadFilterOn = true }
        try await follows("every session again") { list.unreadFilterOn = false }
        try await follows("the Space losing a project") {
            workspace.updateProjectScope(.explicit([fixture.one]), in: workspace.activeSpaceID)
        }
        if mode == .project {
            try await follows("collapsing a folder") { list.toggleCollapsed(fixture.one) }
        }
        if mode == .todo {
            let row = SidebarRow.recent(try SessionSearchTests.info(
                fixture.ids[0], name: "First saved", workspace: fixture.one))
            workspace.setStarred(false, sessionID: fixture.ids[0])
            try await follows("marking done") { workspace.setDone(list.doneAction(for: row) == .markDone, row: row) }
        }
    }

    /// Pinned sorts by status, so reading a pin moves it below the unread ones. Stepping visits
    /// each pin once all the same, but follows any other move.
    @Test(arguments: [SidebarGroupMode.status, .todo])
    func steppingVisitsEachPinOnceAsTheyAreRead(mode: SidebarGroupMode) throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.tearDown() }
        let (workspace, list) = (fixture.workspace, fixture.list)
        let history = workspace.resources.sessionHistory
        let ids = fixture.panes.compactMap(\.sessionID)
        defer { for id in ids { history.setStarred(false, sessionID: id) } }
        for id in ids + [fixture.ids[0]] { history.setStarred(true, sessionID: id) }
        for pane in fixture.panes { pane.unseen = true }
        func pins() -> [String] {
            list.flatSections().first { $0.kind == .pinned }?.entries.map(\.row.key) ?? []
        }
        func read(_ key: String) throws {
            let pane = try #require(fixture.panes.first { SidebarRow.pane($0).key == key })
            list.willSelect(pane)
            workspace.selected = pane.id
            pane.unseen = false
        }
        let before = pins()
        #expect(before.count == 3)
        try read(before[0])
        #expect(pins().first == before[1])
        #expect(list.orderAroundReadSelection(pins()) == before)
        list.willStep(to: before[1])
        try read(before[1])
        #expect(list.orderAroundReadSelection(pins()) == before)

        // Chosen by hand, and then running: its place is the one on screen.
        try read(before[1])
        let id = try #require(workspace.selectedPane?.sessionID)
        workspace.resources.allHostStatuses[id] = HostStatus(
            hostID: "h", pid: 1, sessionID: id, state: "working", title: "", outcome: "", turns: 1,
            unseen: false, updated: 1, workspace: fixture.one)
        history.publish()
        #expect(pins().first == before[1])
        #expect(list.orderAroundReadSelection(pins()) == pins())
    }

    @Test func aRunningPinIsStillListedWithWhatRuns() throws {
        let fixture = try Fixture(mode: .status)
        defer { fixture.tearDown() }
        let resources = fixture.workspace.resources, id = fixture.ids[0]
        resources.allHostStatuses[id] = HostStatus(
            hostID: "h", pid: 1, sessionID: id, state: "working", title: "First saved", outcome: "", turns: 1,
            unseen: false, updated: 1, workspace: fixture.one)
        resources.sessionHistory.setStarred(true, sessionID: id)
        resources.sessionHistory.publish()
        #expect(fixture.list.flatSections().first { $0.kind == .running } == nil)
        #expect(fixture.list.runningRows.map(\.sessionID) == [id])
    }

    /// A pin stays in Pinned while it asks and once answered. Only To Do files it, in Done.
    @Test(arguments: [SidebarGroupMode.status, .todo])
    func aSelectedPinStaysInPinnedAsItsStateChanges(mode: SidebarGroupMode) throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.tearDown() }
        let (workspace, list) = (fixture.workspace, fixture.list)
        let resources = workspace.resources
        let pane = fixture.panes[0]
        let id = try #require(pane.sessionID)
        defer {
            resources.attention.dismiss(id)
            resources.sessionHistory.forgetDone([id])
        }
        func place() -> SidebarFlatSectionKind? {
            list.flatSections().first { $0.entries.contains { $0.row.sessionID == id } }?.kind
        }
        // A pinned row stays in its section, whatever it asks for.
        resources.sessionHistory.setStarred(true, sessionID: id)
        defer { resources.sessionHistory.setStarred(false, sessionID: id) }
        #expect(place() == .pinned)

        resources.attention.receive(
            SessionAttention(id: "flag-\(id)", sessionID: id, kind: "question", message: "Which one?"))
        list.willSelect(pane)
        workspace.selected = pane.id
        #expect(place() == .pinned)

        // Answered while still open.
        resources.attention.dismiss(id)
        #expect(place() == .pinned)

        // Done without the user asking, as a delivered change is.
        resources.sessionHistory.setDone(true, sessionID: id)
        #expect(place() == (mode == .todo ? .done : .pinned))
        #expect(workspace.selected == pane.id)
    }

    /// The button under a session's latest answer does what the one on its row does, in To Do only.
    @Test func theAnswersDoneButtonFollowsTheRow() async throws {
        let fixture = try Fixture(mode: .todo)
        defer { fixture.tearDown() }
        let (workspace, list) = (fixture.workspace, fixture.list)
        let pane = fixture.panes[0]
        let id = try #require(pane.sessionID)
        defer { workspace.resources.sessionHistory.forgetDone([id]) }
        let doc = TranscriptScrollView(
            typography: .shared, theme: .make(background: .black, foreground: .white)).transcriptDocumentView
        func shows(_ action: DoneAction?) async throws {
            for _ in 0..<100 where doc.doneAction != action { try await Task.sleep(for: .milliseconds(10)) }
            #expect(doc.doneAction == action)
            #expect(list.doneAction(for: .pane(pane)) == action)
        }
        doc.doneSync.connect(pane: pane, workspace: workspace)
        try await shows(.markDone)
        doc.doneSync.onDone?(.markDone)
        try await shows(.reopen)
        doc.doneSync.onDone?(.reopen)
        try await shows(.markDone)
        list.setGroupMode(.project)
        try await shows(nil)
        list.setGroupMode(.todo)
        try await shows(.markDone)
        doc.doneSync.disconnect()
        #expect(doc.doneAction == nil)
    }

    /// An opened reply stays in Unread until it is read, then is seen leaving for Read while still open.
    @Test func readingAnOpenReplyShowsItMovingToRead() throws {
        let fixture = try Fixture(mode: .status)
        defer { fixture.tearDown() }
        let (workspace, list) = (fixture.workspace, fixture.list)
        let readState = workspace.resources.readState
        let (pane, other) = (fixture.panes[0], fixture.panes[1])
        let id = try #require(pane.sessionID)
        defer { readState.forgetUnread(id) }
        workspace.selected = other.id
        pane.unseen = true
        readState.responseUnseen(id)
        let move = SidebarReadMove()
        move.sync(list.flatSections())

        list.willSelect(pane)
        workspace.selected = pane.id
        move.sync(list.flatSections())
        #expect(list.flatSections().first { $0.kind == .unread }?.entries.map(\.row.sessionID) == [id])
        #expect(move.arrivals == 0)

        pane.unseen = false
        readState.forgetUnread(id)
        move.sync(list.flatSections())
        let key = Unread.key(sessionID: id, paneID: pane.id)
        #expect(move.key == key)
        #expect(move.arrivals == 1)
        func folded() -> String? {
            let read = list.flatSections().first { $0.kind == .read }?.entries ?? []
            return move.foldedRow(of: read, open: list.selectedRowKey)?.row.key
        }
        #expect(folded() == key)

        // Stepping through the rest goes on from where it was, not from the top.
        #expect(list.orderAroundReadSelection(["x", "y"])?.contains(key) == true)
        let old = list.groupMode
        list.groupMode = .none
        #expect(list.orderAroundReadSelection(["x", "y"]) == nil)
        list.groupMode = old

        // Left, it is still where it was.
        move.note(key)
        list.willSelect(other)
        workspace.selected = other.id
        move.sync(list.flatSections())
        #expect(move.arrivals == 1)
    }

    /// Folded Read keeps the way back to the last session read, and only that one.
    @Test func foldedReadShowsTheLastSessionRead() throws {
        let fixture = try Fixture(mode: .status)
        defer { fixture.tearDown() }
        let list = fixture.list, move = SidebarReadMove()
        let read = try #require(list.flatSections().first { $0.kind == .read }).entries
        let keys = read.map(\.row.key)
        try #require(keys.count >= 3)
        // Nothing read yet since launch: the newest.
        #expect(move.foldedRow(of: read, open: nil)?.row.key == keys[0])
        // One leaves Unread, then the next takes its place.
        move.sync(unread: [keys[1], keys[2]], read: [keys[0]])
        move.sync(unread: [keys[2]], read: [keys[0], keys[1]])
        #expect(move.foldedRow(of: read, open: nil)?.row.key == keys[1])
        #expect(move.arriving == keys[1])
        move.sync(unread: [], read: Set(keys))
        #expect(move.foldedRow(of: read, open: nil)?.row.key == keys[2])
        // Drawn again while it is still dropping in.
        #expect(move.foldedRow(of: read, open: nil)?.row.key == keys[2])
        #expect(move.arriving == keys[2])
        // An open one shows itself, and stays when another session is selected. That is no arrival.
        #expect(move.foldedRow(of: read, open: keys[0])?.row.key == keys[0])
        #expect(move.arriving == nil)
        move.note(keys[0])
        #expect(move.foldedRow(of: read, open: "elsewhere")?.row.key == keys[0])
        // Archived or unread again: the one read before it.
        #expect(move.foldedRow(of: Array(read.dropFirst()), open: nil)?.row.key == keys[2])
        #expect(move.arriving == nil)
        #expect(move.foldedRow(of: [], open: nil) == nil)
    }

    /// Long unused is done without a mark; a prompt brings it back before its turn starts.
    @Test func aPromptBringsAQuietSessionBackToToDo() throws {
        let fixture = try Fixture(mode: .todo)
        defer { fixture.tearDown() }
        let pane = fixture.panes[0]
        let id = try #require(pane.sessionID)
        let history = fixture.workspace.resources.sessionHistory
        let quietDays = history.doneAfterDays
        history.doneAfterDays = 3
        defer {
            history.doneAfterDays = quietDays
            history.forgetDone([id])
        }
        history.allHistory.append(try SessionSearchTests.info(id, name: "Quiet", workspace: fixture.one))
        history.publish()
        func section() -> SidebarFlatSectionKind? {
            fixture.list.flatSections().first { $0.entries.contains { $0.row.sessionID == id } }?.kind
        }
        fixture.workspace.selected = pane.id
        #expect(section() == .done)
        fixture.workspace.adopt(pane)
        pane.composer.noteUserSubmit(isPrompt: false)
        #expect(section() == .done)
        pane.composer.noteUserSubmit()
        #expect(section() == .todo)
    }

    @Test func markAllDoneLeavesPinnedAndWaitingSessions() throws {
        let fixture = try Fixture(mode: .todo)
        defer { fixture.tearDown() }
        let workspace = fixture.workspace, history = workspace.resources.sessionHistory
        let attention = workspace.resources.attention
        let ids = (0..<3).map { "all-done-\($0)-\(UUID().uuidString.lowercased())" }
        defer {
            history.forgetDone(Set(ids))
            if history.isStarred(ids[1]) { workspace.toggleStar(ids[1]) }
            attention.dismiss(ids[2])
        }
        let infos = try ids.map { try SessionSearchTests.info($0, name: "One", workspace: fixture.one) }
        history.allHistory.append(contentsOf: infos)
        let rows = infos.map(SidebarRow.recent)
        for id in ids { history.setDone(false, sessionID: id) }
        workspace.toggleStar(ids[1])
        attention.receive(SessionAttention(id: "flag", sessionID: ids[2], kind: "incomplete", message: "Unfinished"))
        history.publish()
        #expect(rows.map(fixture.list.marksDoneWithAll) == [true, false, false])
        let facts = workspace.rowFacts
        func offer(responded: Date?) -> MarkAllDone {
            .init(startsFresh: false, items: rows.map {
                .init(id: $0.key, title: "", project: "", lastUsed: nil, response: responded, hold: nil)
            })
        }
        // It replied after the question was put.
        let all = Set(rows.map(\.key))
        workspace.finish(offer(responded: .distantPast), picked: all)
        #expect(rows.map(fixture.list.doneAction) == [.markDone, .markDone, .markDone])
        workspace.finish(offer(responded: facts.responseDate(for: rows[0])), picked: all)
        #expect(rows.map(fixture.list.doneAction) == [.reopen, .markDone, .markDone])
        #expect(attention.event(for: ids[2]) != nil)
    }

    @Test func markAllDoneOffersWhatNothingWaitsOnAndSaysWhyOfTheRest() async throws {
        let fixture = try Fixture(mode: .status)
        defer { fixture.tearDown() }
        let (workspace, list) = (fixture.workspace, fixture.list)
        let history = workspace.resources.sessionHistory
        let ids = (0..<3).map { "all-\($0)-\(UUID().uuidString.lowercased())" }
        defer {
            for id in ids { workspace.resources.readState.forgetUnread(id) }
            history.forgetDone(Set(ids))
        }
        let saved = history.allHistory + (try ids.map {
            try SessionSearchTests.info($0, name: "One", workspace: fixture.one)
        })
        history.accept(.init(
            listed: saved, archived: [], hosted: [], lockedRunning: [], stoppedEntries: [:], attention: [:], gone: []))
        for id in ids { history.setDone(false, sessionID: id) }
        workspace.resources.readState.markUnread(ids[1])
        fixture.panes[0].composer.quotes = [try #require(ComposerQuote(text: "some text", origin: .reply))]
        history.publish()

        // Coming to To Do by hand offers it.
        workspace.chooseSidebarView(.todo)
        for _ in 0..<250 where list.markingAllDone == nil { try await Task.sleep(for: .milliseconds(20)) }
        let offer = try #require(list.markingAllDone)
        #expect(offer.startsFresh)
        let holds = Dictionary(uniqueKeysWithValues: offer.items.map { ($0.id, $0.hold) })
        let keys = ids.map { Unread.key(sessionID: $0, paneID: nil) }
        #expect(holds[keys[0]] == .some(nil) && holds[keys[1]] == "You haven't read the reply")
        #expect(offer.held.contains { $0.hold == "Has an unsent message" })

        workspace.finish(offer, picked: [keys[0]])
        #expect(ids.map { history.doneMarks[$0]?.done } == [true, false, false])
        #expect(!list.markAllDone().items.map(\.id).contains(keys[0]))
    }

    /// Unread is a state of its own: neither getting a reply read nor marking it unread moves
    /// a session between To Do and Done.
    @Test func readingNeverMovesASession() throws {
        let fixture = try Fixture(mode: .todo)
        defer { fixture.tearDown() }
        let (workspace, history) = (fixture.workspace, fixture.workspace.resources.sessionHistory)
        let pane = fixture.panes[0]
        let id = try #require(pane.sessionID)
        defer {
            history.forgetDone([id])
            workspace.resources.readState.forgetUnread(id)
        }
        func section() -> SidebarFlatSectionKind? {
            fixture.list.flatSections().first { $0.entries.contains { $0.row.sessionID == id } }?.kind
        }
        workspace.selected = pane.id
        for (done, expected) in [(false, SidebarFlatSectionKind.todo), (true, .done)] {
            history.setDone(done, sessionID: id)
            for unread in [true, false] {
                workspace.setUnread(unread, row: .pane(pane))
                #expect(pane.unseen == unread)
                #expect(section() == expected)
            }
        }
    }

    /// Mark done after reading: off by default, and then only once the reader leaves.
    @Test func leavingAReadReplyMarksItDoneOnlyWhenTurnedOn() throws {
        let key = HistoryStore.doneAfterReadingKey, saved = UserDefaults.standard.object(forKey: key)
        let fixture = try Fixture(mode: .todo)
        defer {
            UserDefaults.standard.set(saved, forKey: key)
            fixture.tearDown()
        }
        let (workspace, history) = (fixture.workspace, fixture.workspace.resources.sessionHistory)
        let (pane, other) = (fixture.panes[0], fixture.panes[1])
        let id = try #require(pane.sessionID)
        defer {
            history.setStarred(false, sessionID: id)
            history.forgetDone([id])
        }
        func visit(read: Bool = true) {
            workspace.selected = pane.id
            pane.readThisVisit = read
            #expect(history.doneMarks[id] == nil)
            workspace.selected = other.id
            workspace.settleReadSessions()
            #expect(!pane.readThisVisit)
        }
        UserDefaults.standard.removeObject(forKey: key)
        visit()
        #expect(history.doneMarks[id] == nil)

        UserDefaults.standard.set(true, forKey: key)
        visit(read: false)
        #expect(history.doneMarks[id] == nil)
        history.setStarred(true, sessionID: id)
        visit()
        #expect(history.doneMarks[id] == nil)
        history.setStarred(false, sessionID: id)
        visit()
        #expect(history.doneMarks[id]?.done == true && history.doneMarks[id]?.automatic == true)

        // A choice made by hand stands when the reader leaves.
        workspace.selected = pane.id
        pane.readThisVisit = true
        workspace.setDone(false, row: .pane(pane))
        workspace.selected = other.id
        workspace.settleReadSessions()
        #expect(history.doneMarks[id]?.done == false)

        // Still on screen beside the other one, it isn't left until its column closes.
        workspace.selected = pane.id
        pane.readThisVisit = true
        var split = workspace.sessionSplit
        split.open(other.id)
        workspace.sessionSplit = split
        workspace.selected = other.id
        workspace.settleReadSessions()
        #expect(pane.readThisVisit && history.doneMarks[id]?.done == false)
        split = workspace.sessionSplit
        _ = split.remove(pane.id)
        workspace.sessionSplit = split
        workspace.settleReadSessions()
        #expect(history.doneMarks[id]?.done == true)
    }

    @Test func windowChangesTheListDoesNotDrawLeaveItAlone() async throws {
        let fixture = try Fixture(mode: .status)
        let workspace = fixture.workspace
        let window = fixture.mount()
        defer {
            window.contentView = nil
            fixture.tearDown()
        }
        try await settle(window)
        // Laying out the rows looks up the selected one; the Space bar's badge, which does
        // watch the workspace, only reads the groups.
        let selected = fixture.list.selectedPane
        var reads = 0
        fixture.list.selectedPane = {
            reads += 1
            return selected()
        }
        workspace.spaceFraction = 0.4
        workspace.showingArchivedSessions = true
        workspace.showingArchivedSessions = false
        try await settle(window)
        #expect(reads == 0)
        workspace.selected = fixture.panes[0].id
        try await settle(window)
        #expect(reads > 0)
    }

    @Test func listChangesReachTheWorkspaceAndOnlyItsOwnWindow() throws {
        let fixture = try Fixture(mode: .status)
        defer { fixture.tearDown() }
        let first = fixture.workspace
        let second = Workspace(ghostty: first.ghostty, sharing: first)
        var workspaceChanges = 0, otherListChanges = 0
        let watches = [
            first.objectWillChange.sink { workspaceChanges += 1 },
            second.sidebarList.objectWillChange.sink { otherListChanges += 1 },
        ]
        defer { watches.forEach { $0.cancel() } }
        first.sidebarList.hideInactiveProjects = true
        first.sidebarList.unreadFilterOn = true
        first.sidebarList.collapsedForkParents = ["parent"]
        #expect(workspaceChanges >= 3)
        #expect(otherListChanges == 0)
        #expect(!second.sidebarList.hideInactiveProjects && !second.sidebarList.unreadFilterOn)
        #expect(second.sidebarList.collapsedForkParents.isEmpty)
    }

    /// Rebuilding the groups sorts every saved session, so only their inputs may cause it.
    @Test func onlyGroupInputsRebuildTheGroups() async throws {
        let fixture = try Fixture(mode: .status)
        defer { fixture.tearDown() }
        let list = fixture.list
        func builds(after change: () -> Void) async throws -> Int {
            // A change also invalidates once more on the next turn.
            try await Task.sleep(for: .milliseconds(50))
            _ = list.projectGroups
            let before = list.projectGroupsCache.buildCount
            change()
            try await Task.sleep(for: .milliseconds(50))
            _ = list.projectGroups
            return list.projectGroupsCache.buildCount - before
        }
        #expect(try await builds { list.unreadFilterOn = true } == 0)
        #expect(try await builds { list.setProjectFilter([fixture.one]) } == 0)
        #expect(try await builds { list.toggleForkCollapsed("parent") } == 0)
        #expect(try await builds { fixture.workspace.spaceFraction = 0.4 } == 0)
        #expect(try await builds { fixture.workspace.selected = fixture.panes[0].id } == 0)
        #expect(try await builds { list.sortMode = list.sortMode == .classic ? .stable : .classic } > 0)
        #expect(try await builds { list.groupMode = .project } > 0)
        #expect(try await builds { fixture.workspace.resources.readState.markUnread(fixture.ids[0]) } > 0)
    }

    @Test func clearActiveFiltersResetsProjectUnreadAndHideInactiveFilters() throws {
        let fixture = try Fixture(mode: .project)
        defer { fixture.tearDown() }
        let list = fixture.list
        list.setProjectFilter([fixture.one])
        list.unreadFilterOn = true
        list.hideInactiveProjects = true

        #expect(!list.activeProjectFilter.isEmpty)
        #expect(list.unreadFilterOn)
        #expect(list.hideInactiveProjects)

        list.clearActiveFilters()

        #expect(list.activeProjectFilter.isEmpty)
        #expect(!list.unreadFilterOn)
        #expect(!list.hideInactiveProjects)
    }
}
