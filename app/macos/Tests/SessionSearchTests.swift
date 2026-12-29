import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// The sidebar's session search: local title matching, merging in the helper's
/// conversation matches, and reading its replies.
struct SessionSearchTests {
    typealias Model = SessionSearchModel

    static func info(
        _ id: String, name: String, workspace: String = "/repo", project: String? = nil,
        updated: String = "2026-01-02T00:00:00Z"
    ) throws -> SessionInfo {
        var fields: [String: Any] = [
            "id": id, "workspace": workspace, "updated": updated, "name": name, "turns": 1,
        ]
        if let project { fields["project"] = project }
        let data = try JSONSerialization.data(withJSONObject: fields)
        return try JSONDecoder().decode(SessionInfo.self, from: data)
    }

    @Test func titlesMatchEveryWordInTitleFolderOrIDWithinTheProject() throws {
        let sessions = [
            try Self.info("aaa11111", name: "Fix sidebar flicker"),
            try Self.info("bbb22222", name: "Ghostty lock bump", workspace: "/other"),
            try Self.info("ccc33333", name: "Sidebar search", workspace: "/repo/.worktrees/w1", project: "/repo"),
        ]
        let names = { (found: [SessionInfo]) in found.map(\.id) }
        #expect(names(Model.titleMatches(sessions, query: "SIDEBAR", projectPath: "/repo", limit: 10))
            == ["aaa11111", "ccc33333"])
        // Every word, in any field: the worktree's folder name counts.
        #expect(names(Model.titleMatches(sessions, query: "sidebar w1", projectPath: "/repo", limit: 10))
            == ["ccc33333"])
        #expect(names(Model.titleMatches(sessions, query: "bbb2", projectPath: nil, limit: 10)) == ["bbb22222"])
        #expect(Model.titleMatches(sessions, query: "ghostty", projectPath: "/repo", limit: 10).isEmpty)
        // No query lists recent sessions, up to the limit.
        #expect(names(Model.titleMatches(sessions, query: "", projectPath: nil, limit: 2)) == ["aaa11111", "bbb22222"])
    }

    @Test func conversationHitsJoinTheirTitleRowOrFollowAsTheirOwn() throws {
        let known = [
            try Self.info("aaa11111", name: "Fix sidebar flicker"),
            try Self.info("bbb22222", name: "Renamed later"),
        ]
        let turn = HistorySearchHit.Turn(turnID: "run-1", time: "", snippet: "…the sidebar redraw")
        let hits = [
            HistorySearchHit(
                sessionID: "aaa11111", title: "", workspace: "/repo", updated: "", turns: [turn]),
            HistorySearchHit(
                sessionID: "bbb22222", title: "Old title", workspace: "/repo", updated: "", turns: [turn]),
            HistorySearchHit(
                sessionID: "zzz99999", title: "", workspace: "/gone", updated: "2026-01-01T00:00:00Z", turns: []),
        ]
        let rows = Model.merge(titles: [known[0]], hits: hits, known: known)
        #expect(rows.titles.map(\.id) == ["aaa11111"])
        #expect(rows.titles[0].turns == [turn])
        #expect(rows.content.map(\.id) == ["bbb22222", "zzz99999"])
        // The sidebar's own label wins; a session it doesn't know keeps the helper's.
        #expect(rows.content.map(\.title) == ["Renamed later", "Untitled session"])
        #expect(rows.content[1].updatedDate != nil)
        let local = Model.merge(titles: [known[0]], hits: hits, known: known, projects: ["/repo"])
        #expect(local.content.map(\.id) == ["bbb22222"])
        #expect(Model.merge(titles: [], hits: hits, known: known, projects: []).content.isEmpty)
    }

    @Test @MainActor func clearingSearchMovesContentHitsIntoRecentWithoutStaleSelections() throws {
        let sessions = [
            try Self.info("one", name: "Discounts"), try Self.info("two", name: "Fix tests"),
            try Self.info("three", name: "Order totals"),
        ]
        let turn = HistorySearchHit.Turn(turnID: "t", time: "", snippet: "discount")
        let hit = HistorySearchHit(
            sessionID: "three", title: "", workspace: "/repo", updated: "", turns: [turn])
        let matches = Model.merge(titles: [sessions[0]], hits: [hit], known: sessions)
        let filtered = Model.Rows(titles: matches.titles, content: matches.content)
        #expect(filtered.targets.map(\.id) == ["one", "three#t"])
        #expect(filtered.lines(recent: false).map(\.heading?.title) == ["Sessions", "In conversations"])
        // A session only its conversation matched is named above its first match.
        #expect(filtered.lines(recent: false).map(\.caption?.id) == [nil, "three"])

        let search = Model()
        search.query = "discount"
        search.moveSelection(by: 1, count: filtered.targets.count)
        #expect(filtered.targets[search.selection].id == "three#t")
        search.query = ""
        let recent = search.rows(sessions: sessions)
        #expect(recent.targets.map(\.id) == ["one", "two", "three"])
        #expect(recent.lines(recent: true).map(\.heading?.title) == ["Recent", nil, nil])
        #expect(recent.titles.allSatisfy { $0.turns.isEmpty })
        #expect(recent.targets[search.selection].id == "one")
        search.moveSelection(by: 1, count: recent.targets.count)
        #expect(recent.targets[search.selection].id == "two")
    }

    @Test func aSessionListsItsBestMatchesUntilAskedForTheRest() {
        func row(_ count: Int) -> SessionSearchRow {
            SessionSearchRow(
                id: "s", title: "S", workspace: "/repo", worktreeName: nil, updatedDate: nil,
                turns: (0..<count).map { .init(turnID: "t\($0)", time: "", snippet: "") })
        }
        let few = Model.Rows(titles: [row(4)], content: [])
        #expect(few.targets.map(\.id) == ["s", "s#t0", "s#t1", "s#t2", "s#t3"])
        var many = Model.Rows(titles: [], content: [row(6)])
        #expect(many.targets.map(\.id) == ["s#t0", "s#t1", "s#t2", "s#more"])
        many.expandedIDs = ["s"]
        #expect(many.targets.count == 6)
    }

    @Test @MainActor func reopeningReturnsToTheMatchThatWasOpened() {
        func reopened(selecting index: Int, opened: String?) -> String? {
            let model = Model()
            let space = UUID()
            model.begin(projectPath: nil, spaceID: space, projects: nil)
            model.query = "discount"
            model.selection = index
            model.end(targetIDs: ["one", "one#t1", "two#t2"], openedID: opened)
            model.begin(projectPath: nil, spaceID: space, projects: nil)
            defer { model.end() }
            return model.pendingSelectionID
        }
        #expect(reopened(selecting: 2, opened: "two") == "two#t2")
        #expect(reopened(selecting: 0, opened: "two") == "two")
        #expect(reopened(selecting: 1, opened: nil) == "one#t1")
        // Its session stands in for a match, or a match for its session.
        #expect(Model.restoredSelection(pendingID: "two", ids: ["one", "two#t2"]) == 1)
    }

    @Test @MainActor func rowsSlidingUnderAStillPointerAreNotHovered() {
        let model = Model()
        model.noteKey(pointer: NSPoint(x: 5, y: 5))
        #expect(!model.pointerEntered("one", at: NSPoint(x: 5, y: 5)))
        #expect(model.pointerEntered("one", at: NSPoint(x: 5, y: 6)))
        #expect(!model.pointerEntered("one", at: NSPoint(x: 5, y: 7)))
        #expect(!model.pointerLeft("two"))
        #expect(model.pointerLeft("one"))
    }

    @Test func highlightingMarksEveryMatchCaseInsensitively() {
        let text = Model.highlighted("Sidebar and SIDEBAR search", terms: .init(query: "sidebar zzz"))
        let marked = text.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(text[$0.range].characters) }
        #expect(marked == ["Sidebar", "SIDEBAR"])
        #expect(String(text.characters) == "Sidebar and SIDEBAR search")
    }

    @Test @MainActor func retryKeepsTitleResultsAndRestartsTheSameSearch() throws {
        let model = Model()
        model.begin(projectPath: "/repo", spaceID: UUID(), projects: nil, explicitProject: true)
        defer { model.end() }
        model.query = "sidebar"
        model.conversationSearchFailed()
        #expect(model.failed && !model.searching)
        let sessions = [try Self.info("abc", name: "Sidebar search")]
        #expect(model.rows(sessions: sessions).titles.map(\.id) == ["abc"])
        let focus = model.focusRequest
        model.retry()
        #expect(!model.failed && model.searching)
        #expect(model.focusRequest > focus)
        #expect(model.query == "sidebar" && model.scope == .project)
        model.conversationSearchFailed()
        model.query = ""
        #expect(!model.failed && !model.searching)
    }

    @Test func repliesDecode() throws {
        let line = """
            {"id": 3, "pending": 2, "sessions": [{"session_id": "s1", "title": "T", "workspace": "/w",
             "updated": "u", "turns": [{"turn_id": "r1", "time": "t", "snippet": "x"}]}]}
            """
        let reply = try JSONDecoder().decode(HistorySearchReply.self, from: Data(line.utf8))
        #expect(reply.id == 3 && reply.pending == 2 && reply.error == nil)
        #expect(reply.sessions?.first?.turns.first?.turnID == "r1")
        let failed = try JSONDecoder().decode(
            HistorySearchReply.self, from: Data(#"{"id": null, "error": "boom"}"#.utf8))
        #expect(failed.error == "boom" && failed.sessions == nil)
    }

    @Test func repliesSplitOnNewlinesAndKeepAPartialLine() {
        var buffer = Data("{\"id\": 1}\nnot json\n{\"id\": 2}\n{\"id\"".utf8)
        let replies = HistorySearchClient.replies(consuming: &buffer)
        #expect(replies.map(\.id) == [1, 2])
        #expect(String(decoding: buffer, as: UTF8.self) == "{\"id\"")
    }

    @Test func searchWidensTheSidebarButLeavesSomeSessionShowing() {
        #expect(SidebarLayout.searchWidth(250, totalWidth: 1400) == 480)
        #expect(SidebarLayout.searchWidth(500, totalWidth: 1400) == 500)
        #expect(SidebarLayout.searchWidth(250, totalWidth: 600) == 400)
        #expect(SidebarLayout.searchWidth(250, totalWidth: 300) == 250)
    }

    @Test @MainActor func searchReflowsTheSessionWhenRoomyAndFloatsWhenTight() {
        typealias Layout = SidebarLayout
        // 1400 - 480 leaves 920 for the session: it moves over.
        #expect(Layout.searchPresentation(sidebarWidth: 250, totalWidth: 1400)
            == .init(panelWidth: 480, reflows: true))
        // 1100 - 480 leaves 620: search floats over the session behind a scrim.
        #expect(Layout.searchPresentation(sidebarWidth: 250, totalWidth: 1100)
            == .init(panelWidth: 480, reflows: false))
        let threshold = 480 + ChromeStyle.panelOuterInset + InspectorState.splitMinContainerWidth
        #expect(!Layout.searchPresentation(sidebarWidth: 250, totalWidth: threshold - 1).reflows)
        #expect(Layout.searchPresentation(sidebarWidth: 250, totalWidth: threshold).reflows)
        // No wider than the sidebar covers nothing, so there is nothing to float.
        #expect(Layout.searchPresentation(sidebarWidth: 250, totalWidth: 300)
            == .init(panelWidth: 250, reflows: true))
        #expect(Layout.searchPresentation(sidebarWidth: 500, totalWidth: 900)
            == .init(panelWidth: 500, reflows: true))
    }

    @Test @MainActor func searchMeasuresTheActualSessionsSplitOnEitherSide() {
        var layout = SpaceLayout()
        layout.split(with: .board, onLeft: false)
        func reflows(_ fraction: CGFloat) -> Bool {
            SidebarLayout.searchPresentation(
                sidebarWidth: 250, totalWidth: 1800, layout: layout, fraction: fraction).reflows
        }
        #expect(!reflows(0.5))
        #expect(reflows(0.7))
        layout.swapSides()
        #expect(!reflows(0.7))
        #expect(reflows(0.3))
        #expect(!SidebarLayout.searchPresentation(
            sidebarWidth: 250, totalWidth: 1400, sessionColumns: 2).reflows)
    }

    @Test @MainActor func searchProtectsBothPanesWhenNeitherIsSessions() {
        var layout = SpaceLayout()
        layout.activate(.terminal)
        layout.split(with: .board)
        func reflows(_ width: CGFloat, _ fraction: CGFloat = 0.5) -> Bool {
            SidebarLayout.searchPresentation(
                sidebarWidth: 250, totalWidth: width, layout: layout, fraction: fraction).reflows
        }
        #expect(!reflows(1400))
        #expect(reflows(2400))
        #expect(!reflows(2400, 0.25))
        #expect(!reflows(2400, 0.75))
        layout.maximize()
        #expect(reflows(1400))
    }

    @Test @MainActor func searchPeekClearsResultsOverTheWholeWorkspaceOrCentersWhenTooTight() {
        for width: CGFloat in [700, 900, 940, 1100, 1420] {
            let preview = PeekOverlay.searchLayout(totalWidth: width, panelWidth: 480)
            let usable = width - preview.leading - ChromeStyle.panelOuterInset - preview.sideInset * 2
            #expect(usable >= 400)
            #expect(preview.sideInset >= 16)
            #expect(preview.leading == (width < 920 ? 0 : 480))
        }
    }

    @Test func closedSearchRemembersItsQueryAndSelection() {
        let memory = Model.remembering(query: "discount", scope: .project, projectPath: "/repo", selectedID: "aaa")
        #expect(memory == .init(query: "discount", scope: .project, projectPath: "/repo", selectedID: "aaa"))
        // Clearing the query first (Esc) closes without remembering.
        #expect(Model.remembering(query: "  ", scope: .project, projectPath: "/repo", selectedID: "aaa") == nil)
    }

    @Test func rememberedSearchReturnsInItsProjectOrFromAnywhereForAllProjects() {
        let project = Model.Memory(query: "discount", scope: .project, projectPath: "/repo", selectedID: "aaa")
        #expect(Model.restoring(project, projectPath: "/repo") == project)
        #expect(Model.restoring(project, projectPath: "/other") == nil)
        #expect(Model.restoring(project, projectPath: nil) == nil)
        // Opening an All Spaces result usually switches project; coming back still finds it.
        let all = Model.Memory(query: "discount", scope: .all, projectPath: "/repo", selectedID: "bbb")
        #expect(Model.restoring(all, projectPath: "/other") == all)
        #expect(Model.restoring(nil, projectPath: "/repo") == nil)
    }

    @Test func rememberedRowIsReselectedOnceListed() {
        #expect(Model.restoredSelection(pendingID: "bbb", ids: ["aaa", "bbb"]) == 1)
        // Conversation matches arrive later: not listed yet, keep waiting.
        #expect(Model.restoredSelection(pendingID: "zzz", ids: ["aaa", "bbb"]) == nil)
        #expect(Model.restoredSelection(pendingID: nil, ids: ["aaa"]) == nil)
    }

    @Test @MainActor func spaceSearchScopesRecentsAndWorktreesBeforeLimiting() throws {
        let sessions = try (0..<Model.recentLimit).map {
            try Self.info("other\($0)", name: "Match", workspace: "/other")
        } + [Self.info("worktree", name: "Match", workspace: "/tree", project: "/repo")]
        let model = Model()
        model.begin(projectPath: nil, spaceID: UUID(), projects: ["/repo"])
        #expect(model.scope == .space)
        #expect(model.rows(sessions: sessions).titles.map(\.id) == ["worktree"])
        model.query = "M"
        #expect(model.rows(sessions: sessions).titles.map(\.id) == ["worktree"])
        model.scope = .all
        #expect(model.rows(sessions: sessions).titles.first?.id == "other0")
        model.end()
        model.begin(projectPath: nil, spaceID: UUID(), projects: [])
        #expect(model.rows(sessions: sessions).titles.isEmpty)
        model.scope = .all
        #expect(!model.rows(sessions: sessions).titles.isEmpty)
    }

    @Test @MainActor func searchRestorationIsLocalToTheOriginatingSpace() {
        let model = Model()
        let first = UUID(), second = UUID()
        model.begin(projectPath: "/repo", spaceID: first, projects: nil)
        #expect(model.scope == .space)
        model.scope = .all
        model.query = "a"
        model.end(openedID: "saved")
        model.begin(projectPath: "/repo", spaceID: second, projects: ["/repo"])
        #expect(model.scope == .space && model.query.isEmpty)
        model.end()
        model.begin(projectPath: "/other", spaceID: first, projects: nil)
        #expect(model.scope == .all && model.query == "a" && model.pendingSelectionID == "saved")
        model.end()
        model.begin(projectPath: "/repo", spaceID: first, projects: nil, explicitProject: true)
        #expect(model.scope == .project && model.query.isEmpty)
    }

    @Test @MainActor func closingReturnsWhereTheSearchWasOpenedFromOnce() {
        let model = Model()
        let responder = NSView()
        model.begin(projectPath: nil, spaceID: UUID(), projects: nil,
                    origin: .init(responder: responder, surface: .board))
        #expect(model.isActive)
        let origin = model.end()
        #expect(!model.isActive)
        #expect(origin?.responder === responder && origin?.surface == .board)
        #expect(model.end() == nil)
    }

    @Test @MainActor func aMissingRememberedRowDoesNotOverrideLaterSelection() {
        let model = Model()
        let space = UUID()
        model.begin(projectPath: "/repo", spaceID: space, projects: nil)
        model.query = "a"  // Local titles only; no outstanding content search.
        model.end(openedID: "archived")
        model.begin(projectPath: "/repo", spaceID: space, projects: nil)
        #expect(model.pendingSelectionID == "archived")
        #expect(!model.applyPendingSelection(ids: ["remaining"]))
        #expect(model.pendingSelectionID == nil)
        #expect(!model.applyPendingSelection(ids: ["remaining", "archived"]))
        #expect(model.selection == 0)
    }

    @Test @MainActor func handledPickerKeysNeverReachTheNewlyFocusedEditor() throws {
        let monitor = PickerKeyMonitor()
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        #expect(monitor.handle(key) === key)
        monitor.handler = { _ in nil }
        #expect(monitor.handle(key) == nil)
        monitor.handler = { $0 }
        #expect(monitor.handle(key) === key)
    }

    @Test func searchKeysMoveOpenPeekAndCloseInOrder() {
        typealias Key = SessionSearchKey
        let none: NSEvent.ModifierFlags = []
        func action(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], empty: Bool = false, peek: Bool = false) -> Key {
            Key.action(keyCode: code, flags: flags, queryIsEmpty: empty, peekIsShowing: peek)
        }
        #expect(action(125) == .move(1))
        #expect(action(45, .control) == .move(1))
        #expect(action(126) == .move(-1))
        #expect(action(35, .control) == .move(-1))
        #expect(action(36) == .open)
        #expect(action(76, none) == .open)
        #expect(action(36, .command) == .alongside)
        #expect(action(76, .command, peek: true) == .alongside)
        #expect(action(36, [.command, .shift]) == .pass)
        // ⌥Return is the keyboard's ⌥-hover: Peek without opening.
        #expect(action(36, .option) == .peek)
        #expect(action(76, .option) == .peek)
        #expect(action(36, [.option, .shift]) == .pass)
        // Esc closes a Peek first, then clears the query, then closes the search.
        #expect(action(53, peek: true) == .dismissPeek)
        #expect(action(53) == .clearQuery)
        #expect(action(53, empty: true) == .close)
        #expect(action(0) == .pass)
    }

    @Test @MainActor func changingScopeWhileActiveRequestsSearchFieldFocus() {
        let model = Model()
        let space = UUID()
        // Inactive scope changes do not request focus.
        let initialFocus = model.focusRequest
        model.scope = .all
        #expect(model.focusRequest == initialFocus)

        model.begin(projectPath: "/repo", spaceID: space, projects: ["/repo"])
        defer { model.end() }
        let afterBegin = model.focusRequest
        #expect(afterBegin > initialFocus)

        // Switching scope while searching immediately requests focus back to the search field.
        model.scope = .project
        let afterProject = model.focusRequest
        #expect(afterProject > afterBegin)

        // Re-assigning the same scope is a no-op on the model.
        model.scope = .project
        #expect(model.focusRequest == afterProject)

        model.scope = .all
        #expect(model.focusRequest > afterProject)
    }

    @Test @MainActor func scopePickerFillsAvailableWidthAndInvokesSelectCallback() {
        #expect(Model.availableScopes(for: "/repo") == [.project, .space, .all])
        #expect(Model.availableScopes(for: nil) == [.space, .all])

        var currentScope: Model.Scope = .space
        var selectCalls = 0
        let picker = SessionSearchScopePicker(
            scopes: [.project, .space, .all],
            selection: .init(get: { currentScope }, set: { currentScope = $0 }),
            onSelect: { selectCalls += 1 }
        )
        let coordinator = picker.makeCoordinator()
        let control = NSSegmentedControl(
            labels: ["Project", "This Space", "All Spaces"],
            trackingMode: .selectOne,
            target: coordinator,
            action: #selector(SessionSearchScopePicker.Coordinator.changed(_:))
        )
        control.controlSize = .small
        control.segmentDistribution = .fillEqually
        control.selectedSegment = 1

        // Clicking a different segment updates scope and notifies focus restoration.
        control.selectedSegment = 2
        coordinator.changed(control)
        #expect(currentScope == .all)
        #expect(selectCalls == 1)

        // Clicking the already-selected segment still notifies focus restoration.
        coordinator.changed(control)
        #expect(currentScope == .all)
        #expect(selectCalls == 2)
    }

    @Test @MainActor func peekHeaderHidesAlongsideButtonWhenNoSessionIsSelected() throws {
        #expect(!PeekHeader<EmptyView, EmptyView>.showsAlongsideButton(hasSelectedPane: false))
        #expect(PeekHeader<EmptyView, EmptyView>.showsAlongsideButton(hasSelectedPane: true))

        // Confirm why it is hidden when selectedPane == nil: both previews resolve to `.show`.
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        #expect(workspace.selectedPane == nil)
        let target = PeekTarget(
            sessionID: "saved-session",
            title: "Saved",
            subtitle: nil,
            directory: "/tmp",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: false,
            paneID: nil,
            info: nil
        )
        #expect(workspace.previewOpening(target).effect == .show)
        #expect(workspace.previewOpeningAlongside(target).effect == .show)
    }
}
