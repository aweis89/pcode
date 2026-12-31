import AppKit
import Combine
import Testing
@testable import Pcode

struct SpacePresentationTests {
    @Test func switchingRetainsTransientStateButRestartOnlyRestoresStableReferences() throws {
        let suite = "SpacePresentationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let work = UUID(), personal = UUID()
        let store = SpacePresentations(defaults: defaults)
        var state = SpacePresentation()
        state.layout.split(with: .board, onLeft: true)
        state.layout.activate(.sessions)
        state.shellDrawerVisible = true
        state.fraction = 0.38
        state.boardProject = "/project"
        state.boardSearch = "temporary search text"
        state.collapsed = ["/project"]
        state.expandedBacklogs = ["/second"]
        state.unreadOnly = true
        state.hideInactiveProjects = true
        state.projectFilter = ["/project"]
        state.sortMode = SidebarSortMode.stable.rawValue
        state.selection = try JSONDecoder().decode(SpacePane.self, from: Data(#"{"sessionID":"saved"}"#.utf8))
        state.selection?.paneID = UUID()
        store[work] = state
        store[personal] = SpacePresentation()
        #expect(store[work]?.boardSearch == state.boardSearch)
        #expect(store[work]?.hideInactiveProjects == true)
        #expect(store[personal]?.hideInactiveProjects == false)
        #expect(store[work]?.selection == state.selection)
        #expect(store[personal]?.layout.focused == .sessions)
        #expect(store[personal]?.layout.right == nil)
        #expect(store[personal]?.boardProject == nil)

        let reopened = SpacePresentations(defaults: defaults)
        let restored = try #require(reopened[work])
        #expect(restored.selection?.sessionID == "saved")
        #expect(restored.selection?.paneID == nil)
        #expect(restored.layout == state.layout)
        #expect(restored.shellDrawerVisible == true)
        #expect(restored.fraction == 0.38)
        #expect(restored.unreadOnly && restored.collapsed == ["/project"])
        #expect(restored.expandedBacklogs == ["/second"])
        #expect(restored.boardSearch.isEmpty)
        #expect(!restored.hideInactiveProjects)
        #expect(store[work]?.projectFilter == ["/project"] && restored.projectFilter.isEmpty)
        #expect(restored.sortMode == state.sortMode)
        reopened[work] = nil
        let afterDeletion = SpacePresentations(defaults: defaults)
        #expect(afterDeletion[work] == nil)
        #expect(afterDeletion[personal] != nil)
    }

    @Test @MainActor func windowStoresRedrawTheirWindowButTypingASearchDoesNot() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        var changes = 0
        let subscription = workspace.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        func published(_ change: () -> Void) -> Int {
            changes = 0
            change()
            return changes
        }
        #expect(published { workspace.navigator.leave(nil) } == 1)
        #expect(published { workspace.shellDrawerVisible = true } == 1)
        let search = workspace.sessionSearch
        #expect(published { search.begin(projectPath: nil, spaceID: UUID(), projects: nil) } == 1)
        #expect(published { search.query = "a" } == 0)
        #expect(published { search.end() } == 1)
    }

    /// Use the test host's one Ghostty instance. Neither presentation starts
    /// application services, attaches to a host, or creates an NSWindow.
    @Test @MainActor func aBoardDecisionRedrawsEveryWindow() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let first = Workspace(ghostty: ghostty)
        let second = Workspace(ghostty: ghostty, sharing: first)
        let project = Paths.normalize("/tmp/board-\(UUID())")
        defer { UserDefaults.standard.removeObject(forKey: BoardDecision.key(project)) }
        var redraws = 0
        let subscription = second.objectWillChange.sink { redraws += 1 }
        defer { subscription.cancel() }
        first.saveBoardDecisions(
            ["done": BoardDecision(sessionID: "done", date: Date(), reason: "Finished")], project: project)
        #expect(redraws == 1)
    }

    @Test @MainActor func overlappingSpacesReserveLivePanesBeforeChoosingFallbacks() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let first = Workspace(ghostty: ghostty)
        let second = Workspace(ghostty: ghostty, sharing: first)
        let resources = first.resources
        resources.activePresentations = { [weak first, weak second] in [first, second].compactMap { $0 } }
        let registry = first.spaceStore
        let one = registry.activeSpaceID
        let two = registry.add(name: "Second").id
        let root = Paths.normalize("/tmp/presentation-\(UUID())")
        let panes = (0..<3).map { index in
            let hostID = "cafe000\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "test-\(index)")
        }
        defer {
            resources.spacePresentations[one] = nil
            resources.spacePresentations[two] = nil
            for pane in panes { pane.composer.stop() }
        }
        resources.panes = panes
        var saved = SpacePresentation()
        saved.selection = SpacePane(panes[0])
        saved.columns = [SpacePane(panes[1]), SpacePane(panes[0])]
        resources.spacePresentations[two] = saved
        first.presentedSpaceID = one
        second.presentedSpaceID = two
        first.waitingForSceneRestore = true
        second.waitingForSceneRestore = true
        first.restorePresentations(legacySelectionID: panes[0].sessionID)
        #expect(first.selectedPane === panes[2])
        #expect(second.selectedPane === panes[0] && second.splitPanes.map(\.id) == [panes[1].id, panes[0].id])
        #expect(first.otherOwner(of: panes[1]) === second)
        #expect(second.serviceOwner === first && first.spaceStore === second.spaceStore)
        #expect(first.switchSpace(two) === second)
        #expect(first.activeSpaceID == one && second.activeSpaceID == two)

        first.pendingSelection.choose("other") { Issue.record("Redirected choice must not run again") }
        first.select(panes[0])
        #expect(first.selectedPane === panes[2] && first.pendingSelection.rowKey == nil)
        let event = SessionAttention(id: "notice", sessionID: "test-0", kind: "question", message: "Ready?")
        first.resources.attention.receive(event)
        #expect(second.attention(for: "test-0") == event)
        #expect(first.activeSpaceID == one && first.selectedPane === panes[2])
        #expect(first.destination(for: "test-0", project: root) === second)
        #expect(first.presentWokenPeek(panes[1]) === second)
        #expect(first.peek.target == nil && first.selectedPane === panes[2])
        #expect(second.selectedPane === panes[0] && second.splitPanes.map(\.id) == [panes[1].id, panes[0].id])

        let opened = try #require(first.openSessionFromNotification(sessionID: event.sessionID))
        #expect(opened === panes[0])
        #expect(first.presentation(for: opened) === second)
        #expect(first.selectedPane === panes[2] && first.activeSpaceID == one)

        second.pendingSelection.choose("stale") { Issue.record("Dismissed presentation must not navigate") }
        second.detachSpacePresentation()
        #expect(second.selected == nil && second.pendingSelection.rowKey == nil)
        #expect(first.otherOwner(of: panes[0]) == nil)
        #expect(first.panes.count == 3)
        first.selected = nil
        first.restoreSpacePanes(nil)
        #expect(first.selectedPane === panes[0])
        first.removeProjectFromSpace(root)
        #expect(first.selected == nil && first.panes.count == 3)
        #expect(!first.includesProject(root))
        #expect(first.sidebarList.projectGroups.allSatisfy { $0.path != root })
        #expect(first.sidebarList.allProjectGroups.contains { $0.path == root })
    }

    @Test @MainActor func reconnectingDraftHostsRestoresSpacesInReverseWindowOrder() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let first = Workspace(ghostty: ghostty)
        let second = Workspace(ghostty: ghostty, sharing: first)
        let resources = first.resources
        let registry = first.spaceStore
        let one = registry.activeSpaceID, two = registry.add(name: "Second").id
        let path = Paths.normalize("/tmp/drafts-\(UUID())")
        let drafts = (0..<3).map { index in
            let host = "beef000\(index)"
            let composer = ComposerSession(
                directory: path, resumeSessionID: nil, launchHostID: host, existingHostID: host)
            return SessionPane(composer: composer, directory: path, projectPath: path, sessionID: nil)
        }
        defer {
            resources.spacePresentations[one] = nil
            resources.spacePresentations[two] = nil
            for pane in drafts { pane.composer.stop() }
        }
        resources.panes = drafts
        resources.activePresentations = { [weak first, weak second] in [second, first].compactMap { $0 } }
        first.presentedSpaceID = one
        second.presentedSpaceID = two
        var state = SpacePresentation()
        state.selection = SpacePane(drafts[0])
        state.columns = [SpacePane(drafts[0]), SpacePane(drafts[1])]
        resources.spacePresentations[one] = try JSONDecoder().decode(
            SpacePresentation.self, from: JSONEncoder().encode(state))
        // The first window restored has no preference. It must skip both reserved hosts.
        first.waitingForSceneRestore = true
        second.waitingForSceneRestore = true
        first.restorePresentations(legacySelectionID: nil)
        #expect(second.selectedPane === drafts[2])
        #expect(first.selectedPane === drafts[0])
        #expect(first.splitPanes.map(\.id) == [drafts[0].id, drafts[1].id])
    }

    @Test @MainActor func sessionColumnsOpenCloseAndSurviveALostSession() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/columns-\(UUID())")
        let panes = (0..<4).map { index in
            let hostID = "c01a000\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "column-\(index)")
        }
        defer {
            for pane in panes { pane.composer.stop() }
        }
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.resources.panes = panes
        workspace.selected = panes[0].id
        // Room for two: the session just asked for shows, and an older one waits.
        workspace.detailSize = CGSize(width: 1200, height: 800)
        // Each preview says what the click after it then does.
        #expect(workspace.previewOpeningAlongside(workspace.peekTarget(for: panes[1])).effect == .add)
        workspace.addSessionColumn(panes[1])
        let hiding = workspace.previewOpeningAlongside(workspace.peekTarget(for: panes[2]))
        #expect(hiding.effect == .replace && hiding.hidden == panes[1].id && hiding.removed == nil)
        #expect(workspace.previewOpening(workspace.peekTarget(for: panes[2])).removed == panes[0].id)
        workspace.addSessionColumn(panes[2])
        let full = workspace.previewOpeningAlongside(workspace.peekTarget(for: panes[3]))
        #expect(full.removed == panes[1].id && full.hidden == panes[2].id && full.landing == 1)
        #expect(workspace.selectedPane === panes[0] && workspace.splitPanes.count == 3)

        // Beside a Board with room for one, the click closes the Board. The preview goes by
        // the width Sessions has then, not the one it has now.
        let shown = workspace.sessionSplit
        workspace.closeSessionColumn(panes[1])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 4000, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: true)
        workspace.window = window
        workspace.spaceLayout.place(.board, beside: .sessions)
        workspace.detailSize.width = 600
        let widened = workspace.previewOpeningAlongside(workspace.peekTarget(for: panes[3]))
        #expect(widened.effect == .add && widened.columns == 3 && widened.landing == 2)
        workspace.window = nil
        workspace.spaceLayout.keep(.sessions)
        workspace.detailSize.width = 1200
        workspace.sessionSplit = shown
        #expect(workspace.isShowingColumn(panes[2].id) && !workspace.isShowingColumn(panes[1].id))

        // Leaving the split keeps the session open, and focus moves to a column still in it.
        #expect(workspace.closeFocusedPane())
        #expect(workspace.splitPanes.map(\.id) == [panes[2].id, panes[1].id])
        #expect(workspace.selectedPane === panes[2] && workspace.panes.contains { $0 === panes[0] })

        var saved = SpacePresentation()
        saved.columns = panes[1...3].map(SpacePane.init)
        saved.zoomed = true
        saved.selection = SpacePane(panes[1])
        workspace.selected = nil
        workspace.resources.panes = [panes[0], panes[2], panes[3]]
        workspace.restoreSpacePanes(saved)
        #expect(workspace.splitPanes.map(\.id) == [panes[2].id, panes[3].id] && workspace.sessionSplit.zoomed)
        #expect(workspace.selectedPane === panes[2])
    }

    /// The session's background once spread up under the title bar, unseen, and took the clicks.
    @Test @MainActor func titleBarIconsOverTheSessionTakeClicks() async throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/title-bar-\(UUID())")
        let session = ComposerSession(
            directory: root, resumeSessionID: nil, launchHostID: "c01c0009", existingHostID: "c01c0009")
        let pane = SessionPane(composer: session, directory: root, projectPath: root, sessionID: "title-bar")
        let autoHide = workspace.sidebar.autoHide
        defer {
            workspace.sidebar.autoHide = autoHide
            session.stop()
        }
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.resources.panes = [pane]
        workspace.selected = pane.id
        // Without a sidebar the session reaches the window's left edge, under these icons.
        workspace.sidebar.autoHide = true

        let controller = WorkspaceController(workspace: workspace)
        let window = try #require(controller.window)
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderBack(nil)
        defer { window.close() }
        let content = try #require(window.contentView)

        // The sidebar button comes after the traffic lights and any tabs.
        let icon = NSPoint(
            x: WindowTitleBar.windowInset(for: workspace)
                + DestinationLayout.compactWidth(sidebarVisible: false, tabCount: workspace.tabs().count)
                + WindowTitleBarMetrics.toggleWidth / 2,
            y: content.bounds.height - workspace.titlebarHeight / 2)
        // The first clicks may come before the window has laid out.
        for _ in 0..<20 where workspace.sidebar.autoHide {
            try await Task.sleep(for: .milliseconds(100))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: icon, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(!workspace.sidebar.autoHide)
    }

    /// ⌘W takes the focused pane off the screen, and ends a session only when it is alone.
    @Test @MainActor func closingAndMaximizingPanesNeverEndsASession() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/panes-\(UUID())")
        let panes = (0..<2).map { index in
            let hostID = "c01c000\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "pane-\(index)")
        }
        defer {
            for pane in panes { pane.composer.stop() }
        }
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.resources.panes = panes
        workspace.selected = panes[0].id
        workspace.detailSize = CGSize(width: 1200, height: 800)

        // Alone, the session is the only thing left to close.
        #expect(!workspace.closeFocusedPane())

        for neighbor in [WorkspaceSurface.board, .terminal] {
            // The session closes from beside its neighbour, which then has the window.
            workspace.spaceLayout.place(neighbor, beside: .sessions)
            #expect(workspace.focusedPane == .surface(.sessions) && workspace.closeFocusedPane())
            #expect(workspace.spaceLayout.visible == [neighbor])
            // So does the neighbour, alone or beside the session.
            #expect(workspace.closeFocusedPane() && workspace.spaceLayout.visible == [.sessions])
            workspace.spaceLayout.split(with: neighbor)
            #expect(workspace.closeFocusedPane() && workspace.spaceLayout.visible == [.sessions])
        }
        #expect(workspace.panes.count == 2 && workspace.selectedPane === panes[0])

        // The window's own ⌘W, with a session selected behind the Board.
        let controller = WorkspaceController(workspace: workspace)
        workspace.spaceLayout.activate(.board)
        controller.close(self)
        #expect(workspace.spaceLayout.visible == [.sessions] && workspace.panes.count == 2)
        workspace.spaceLayout.place(.board, beside: .sessions)
        controller.close(self)
        #expect(workspace.spaceLayout.visible == [.board] && workspace.panes.count == 2)
        workspace.spaceLayout.keep(.sessions)

        // Maximizing one of several sessions hides the others and the surface beside them.
        workspace.sessionSplit.open(panes[1].id)
        workspace.spaceLayout.place(.board, beside: .sessions)
        workspace.toggleMaximize(.session(panes[1].id))
        #expect(workspace.selectedPane === panes[1])
        #expect(workspace.sessionSplit.zoomed && workspace.spaceLayout.visible == [.sessions])
        workspace.toggleMaximize(workspace.focusedPane)
        #expect(!workspace.sessionSplit.zoomed && workspace.spaceLayout.isSplit)
        workspace.spaceLayout.place(.board, beside: .sessions)
        #expect(!workspace.sessionSplit.zoomed)

        // Going to the hidden surface brings the sessions back too.
        workspace.toggleMaximize(workspace.focusedPane)
        workspace.spaceLayout.activate(.board)
        #expect(!workspace.sessionSplit.zoomed && workspace.spaceLayout.isSplit)

        workspace.spaceLayout.activate(.sessions)
        workspace.closeOtherPanes()
        #expect(!workspace.sessionSplit.isSplit && workspace.spaceLayout.visible == [.sessions])
        #expect(workspace.panes.count == 2 && workspace.selectedPane === panes[1])
    }

    /// A split closes inspectors its columns have no room for; leaving it puts them back.
    @Test @MainActor func leavingASplitReopensTheInspectorsItClosed() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/columns-\(UUID())")
        let panes = (0..<3).map { index in
            let hostID = "c01b000\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "inspected-\(index)")
        }
        defer {
            for pane in panes { pane.composer.stop() }
        }
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.resources.panes = panes
        workspace.selected = panes[0].id
        workspace.detailSize = CGSize(width: 1200, height: 800)
        let first = panes[0].inspectorState, second = panes[1].inspectorState

        first.reveal()
        second.close()
        workspace.addSessionColumn(panes[1])
        #expect(!first.isOpen)
        workspace.closeSessionColumn(panes[1])
        #expect(first.isOpen && !second.isOpen)

        // Opened and closed by hand meanwhile: that choice stands.
        workspace.addSessionColumn(panes[1])
        first.reveal()
        first.close()
        workspace.closeSessionColumn(panes[1])
        #expect(!first.isOpen)

        // No room left once the window has narrowed: it would cover the session.
        first.reveal()
        workspace.addSessionColumn(panes[1])
        workspace.detailSize = CGSize(width: 700, height: 800)
        workspace.closeSessionColumn(panes[1])
        #expect(!first.isOpen && !first.closedForSplit)

        // Choosing another session replaces the focused column. The one that left gets its
        // inspector back, and gives it up again on returning to a narrow column.
        workspace.detailSize = CGSize(width: 1200, height: 800)
        first.reveal()
        workspace.addSessionColumn(panes[1])
        workspace.selected = panes[2].id
        #expect(first.isOpen)
        workspace.selected = panes[0].id
        #expect(!first.isOpen && first.closedForSplit)

        // So does a split put back whole, as switching Spaces does.
        let split = workspace.sessionSplit
        workspace.selected = nil
        #expect(first.isOpen)
        workspace.selected = panes[0].id
        workspace.sessionSplit = split
        #expect(!first.isOpen && first.closedForSplit)

        // Unzooming narrows a column whose inspector fitted while it had the whole width.
        workspace.toggleMaximize(workspace.focusedPane)
        first.reveal()
        workspace.closeInspectorsWithoutRoom()
        #expect(first.isOpen)
        workspace.toggleMaximize(workspace.focusedPane)
        workspace.closeInspectorsWithoutRoom()
        #expect(!first.isOpen && first.closedForSplit)

        // Another window's split shares the panes, and changing it leaves this one alone.
        let other = Workspace(ghostty: ghostty, sharing: workspace)
        other.detailSize = workspace.detailSize
        other.selected = panes[2].id
        other.sessionSplit.open(UUID())
        other.selected = nil
        #expect(!first.isOpen && first.closedForSplit)
    }

    /// Peek only draws over Sessions, so a notification's Peek from the board has
    /// to bring Sessions on screen or the card opens with nowhere to render.
    @Test @MainActor func notificationPeekBringsSessionsOnScreen() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        workspace.spaceLayout.activate(.board)
        #expect(!workspace.spaceLayout.visible.contains(.sessions))
        #expect(!workspace.peekNotificationSession("no-such-session-\(UUID().uuidString)"))
        #expect(workspace.spaceLayout.visible.contains(.sessions))
        #expect(!workspace.peek.isShowing)
    }

    @Test @MainActor func refreshingEitherWindowPreservesStableAndRecentPages() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let recent = Workspace(ghostty: ghostty)
        let stable = Workspace(ghostty: ghostty, sharing: recent)
        let resources = recent.resources
        resources.activePresentations = { [weak recent, weak stable] in [recent, stable].compactMap { $0 } }
        let defaults = UserDefaults.standard
        let groupKey = "PCodeWorkspaceSidebarLayoutMode", sortKey = "PCodeWorkspaceSidebarSortMode"
        let group = defaults.string(forKey: groupKey), sort = defaults.string(forKey: sortKey)
        defer {
            defaults.set(group, forKey: groupKey)
            defaults.set(sort, forKey: sortKey)
        }
        recent.sidebarList.groupMode = .project
        recent.sidebarList.sortMode = .classic
        stable.sidebarList.groupMode = .project
        stable.sidebarList.sortMode = .stable
        let path = Paths.normalize("/tmp/page-\(UUID())")
        let outside = path + "-other"
        let registry = recent.spaceStore
        recent.presentedSpaceID = registry.activeSpaceID
        registry.update(recent.activeSpaceID) { $0.projectScope = .explicit([path]) }
        stable.presentedSpaceID = registry.add(name: "Stable").id
        // Undated rows sort by ID in Stable. The on-disk index is newest update first.
        let rows = try (0...HistoryStore.initialRecentLimit).reversed().map { index in
            try SessionSearchTests.info("page-\(index)", name: "Test", workspace: path)
        }
        resources.sessionHistory.allHistory = rows + [try SessionSearchTests.info("other", name: "Other", workspace: outside)]
        func page(_ workspace: Workspace) -> Set<String> {
            Set(workspace.sidebarList.folderGroups.first { $0.path == path }?.recentSessions.map(\.id) ?? [])
        }
        for window in [recent, stable] {
            window.sidebarList.resetHistory()
            #expect(page(recent) == Set(rows.dropLast().map(\.id)))
            #expect(page(stable) == Set(rows.dropFirst().map(\.id)))
            #expect(!recent.sidebarList.projectGroups.contains { $0.path == outside })
            #expect(recent.sidebarList.allProjectGroups.contains { $0.path == outside })
            #expect(stable.sidebarList.projectGroups.contains { $0.path == outside })
        }
        stable.sidebarList.hideInactiveProjects = true
        #expect(page(stable).isEmpty)
        #expect(!page(recent).isEmpty)
        #expect(stable.sidebarList.allProjectGroups.contains { $0.path == path })
    }

    @Test(arguments: SidebarGroupMode.allCases)
    @MainActor func projectFilterLimitsEverySidebarView(mode: SidebarGroupMode) throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let history = workspace.resources.sessionHistory
        let groupKey = "PCodeWorkspaceSidebarLayoutMode"
        let group = UserDefaults.standard.string(forKey: groupKey)
        defer {
            UserDefaults.standard.set(group, forKey: groupKey)
        }
        workspace.sidebarList.groupMode = mode
        let root = Paths.normalize("/tmp/filter-\(UUID())")
        let one = root + "/one", two = root + "/two", three = root + "/three"
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.updateProjectScope(.explicit([one, two, three]), in: workspace.activeSpaceID)
        // Newest first, so every session of `one` is older than a full page of `two`.
        let busy = try (0..<60).map { try SessionSearchTests.info("two-\($0)", name: "Two", workspace: two) }
        let quiet = try (0..<11).map { try SessionSearchTests.info("one-\($0)", name: "One", workspace: one) }
        let last = try SessionSearchTests.info("three-0", name: "Three", workspace: three)
        history.allHistory = busy + quiet + [last]
        workspace.sidebarList.resetHistory()
        func projects() -> Set<String> { Set(workspace.sidebarList.rows.compactMap(\.sessionID).map { String($0.prefix(3)) }) }
        #expect(projects() == ["one", "two", "thr"])

        workspace.sidebarList.setProjectFilter([one])
        #expect(projects() == ["one"])
        if mode != .project {
            #expect(workspace.sidebarList.rows.count == quiet.count)
            #expect(workspace.sidebarList.olderCount == 0)
        }
        workspace.sidebarList.setProjectFilter([one, three])
        #expect(projects() == ["one", "thr"])

        let readState = workspace.resources.readState
        let unread = ["one-0", "two-0"]
        unread.forEach(readState.markUnread)
        defer { unread.forEach(readState.forgetUnread) }
        workspace.sidebarList.setProjectFilter([one])
        #expect(workspace.sidebarList.unreadFilterRows.compactMap(\.row.sessionID) == ["one-0"])
        #expect(workspace.sidebarList.filteredUnreadCount == 1)

        // A filtered project that leaves the Space doesn't leave an empty list behind.
        workspace.updateProjectScope(.explicit([two, three]), in: workspace.activeSpaceID)
        #expect(workspace.sidebarList.activeProjectFilter.isEmpty)
        #expect(projects() == ["two", "thr"])

        // Hiding a filtered project drops it for good; adding one shows it.
        let hidden = UserDefaults.standard.object(forKey: HistoryStore.hiddenKey)
        defer { UserDefaults.standard.set(hidden, forKey: HistoryStore.hiddenKey) }
        workspace.sidebarList.setProjectFilter([two, three])
        workspace.removeFolder(three)
        #expect(workspace.sidebarList.projectFilter == [two])
        let added = FileManager.default.temporaryDirectory.appendingPathComponent("filter-\(UUID())")
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: true)
        defer {
            workspace.removeFolder(added.path)
            try? FileManager.default.removeItem(at: added)
        }
        #expect(workspace.addFolder(added.path))
        #expect(workspace.sidebarList.projectFilter == [two, Paths.normalize(added.path)])
    }

    @Test @MainActor func projectPickerScopesHistoryAndHomeEvenWhenTheSidebarIsEmpty() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let id = workspace.spaceStore.activeSpaceID
        let root = Paths.normalize("/tmp/launcher-\(UUID())")
        let saved = try SessionSearchTests.info("aa000001", name: "Saved", workspace: root + "/.worktrees/a", project: root)
        workspace.resources.sessionHistory.allHistory = [saved, try SessionSearchTests.info("aa000002", name: "Other", workspace: "/other")]
        let hidden = UserDefaults.standard.object(forKey: HistoryStore.hiddenKey)
        defer { UserDefaults.standard.set(hidden, forKey: HistoryStore.hiddenKey) }
        workspace.resources.sessionHistory.hiddenFolders = [root]
        workspace.updateProjectScope(.explicit([]), in: id)
        #expect(workspace.pickerCandidates.isEmpty)
        workspace.updateProjectScope(.explicit([root]), in: id)
        #expect(workspace.pickerCandidates.map(\.path) == [root])
        #expect(workspace.pickerCandidates.first?.recentCount == 1)
        workspace.updateProjectScope(.all, in: id)
        #expect(workspace.pickerCandidates.contains { $0.path == Paths.normalize(NSHomeDirectory()) })
    }

    @Test @MainActor func sidebarSwipeSwitchesSpacesWhenMultipleExistElseSurfaces() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let registry = workspace.spaceStore
        let personal = registry.activeSpaceID
        workspace.presentedSpaceID = personal
        defer {
            workspace.resources.spacePresentations[personal] = nil
        }

        let marker = SwipeMarker.workspace(workspace)

        // Single Space: sidebar swipe falls back to switching workspace surfaces,
        // and swiping the footer bar does not nudge the sidebar.
        #expect(registry.spaces.count == 1)
        let footer = SwipeMarker.space(workspace)
        footer.scrub(0.6, false)
        #expect(workspace.activeSpaceSwipe.amount == 0)
        footer.scrub(0.8, true)
        #expect(workspace.activeSpaceID == personal)

        // Only Sessions has a tab until another surface is added or open.
        workspace.spaceLayout.place(.terminal, beside: .sessions)
        let initialSurface = workspace.spaceLayout.focused
        marker.scrub(0.6, false)
        #expect(workspace.spaceSwipe.amount != 0)
        #expect(workspace.activeSpaceSwipe.amount == 0)
        marker.scrub(0.8, true)
        #expect(workspace.spaceSwipe.amount == 0)
        #expect(workspace.spaceLayout.focused != initialSurface)

        // Add a second Space: sidebar swipe now prioritizes switching Spaces.
        let work = registry.add(name: "Work").id
        defer { workspace.resources.spacePresentations[work] = nil }
        workspace.activateSpace(personal)
        workspace.activateSurface(.sessions)
        #expect(workspace.activeSpaceID == personal)

        // Sub-threshold and cancelled swipes reset progress without switching Spaces.
        marker.scrub(0.3, false)
        #expect(workspace.activeSpaceSwipe.amount == 0.3)
        #expect(workspace.spaceSwipePreview.step == nil)
        #expect(workspace.spaceSwipe.amount == 0)
        marker.scrub(0.3, true)
        #expect(workspace.activeSpaceSwipe.amount == 0)
        #expect(workspace.spaceSwipePreview.step == nil)
        #expect(workspace.activeSpaceID == personal)

        marker.scrub(0.6, false)
        #expect(workspace.activeSpaceSwipe.amount == 0.6)
        #expect(workspace.spaceSwipePreview.step == 1)
        marker.scrub(0, true)
        #expect(workspace.activeSpaceSwipe.amount == 0)
        #expect(workspace.spaceSwipePreview.step == nil)
        #expect(workspace.activeSpaceID == personal)

        // Committed swipe switches Spaces.
        marker.scrub(0.6, false)
        #expect(workspace.activeSpaceSwipe.amount == 0.6)
        #expect(workspace.spaceSwipePreview.step == 1)
        #expect(workspace.spaceSwipe.amount == 0)
        marker.scrub(0.8, true)
        #expect(workspace.activeSpaceSwipe.amount == 0)
        #expect(workspace.spaceSwipePreview.step == nil)
        #expect(workspace.activeSpaceID == work)
        #expect(workspace.spaceLayout.focused == .sessions)

        // Compact title-bar surface switcher stays on surfaces even with multiple Spaces.
        workspace.spaceLayout.place(.terminal, beside: .sessions)
        #expect(workspace.spaceLayout.focused == .sessions)
        let compactSurfaces = SwipeMarker.surfaces(workspace)
        compactSurfaces.scrub(0.8, true)
        #expect(workspace.activeSpaceID == work)
        #expect(workspace.spaceLayout.focused != .sessions)
    }

    @Test func damagedLayoutCannotMountTheSameSurfaceTwice() throws {
        let data = Data(#"{"left":"terminal","right":"terminal","focused":"board","maximized":true}"#.utf8)
        let layout = try JSONDecoder().decode(SpaceLayout.self, from: data)
        #expect(layout.visible == [.terminal])
        #expect(layout.focused == .terminal)
        #expect(layout.right == nil && !layout.maximized)
    }
}
