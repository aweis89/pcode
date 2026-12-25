import AppKit
import Foundation

/// A reference to a pane, not another copy of a running process. The pane ID
/// lives only in memory. A sessionless draft can reconnect to its existing host.
struct SpacePane: Codable, Equatable {
    let sessionID: String?
    let hostID: String?
    var paneID: UUID?
    private enum CodingKeys: CodingKey { case sessionID, hostID }

    init(_ pane: SessionPane) {
        sessionID = pane.sessionID
        hostID = sessionID == nil ? pane.draftHostID : nil
        paneID = pane.id
    }

    func matches(_ pane: SessionPane) -> Bool {
        pane.id == paneID || (sessionID != nil && sessionID == pane.sessionID)
            || (hostID != nil && hostID == pane.composer.existingHostID)
    }
}

extension SessionPane {
    /// Use the same identifier for the open-host list and Space selection.
    var draftHostID: String? {
        guard sessionID == nil else { return nil }
        return composer.hostID ?? hostID ?? composer.existingHostID
    }
}

/// The part of a presentation that can be recreated without a window. Never
/// persist searches, page titles, draft text or live view references here.
struct SpacePresentation: Codable {
    var selection: SpacePane?
    /// Every session of a side by side split, `selection` included, left to right.
    var columns: [SpacePane]?
    /// One of `columns` is maximized over the others.
    var zoomed: Bool?
    var shellDrawerVisible = false
    var paneReferences: [SpacePane] { [selection].compactMap { $0 } + (columns ?? []) }
    var sessionIDs: [String] { paneReferences.compactMap(\.sessionID) }
    var layout = SpaceLayout()
    var fraction: CGFloat = 0.5
    var boardProject: String?
    var collapsed: Set<String> = []
    // Like the sidebar filter itself, this survives switching Spaces, not a restart.
    var hideInactiveProjects = false
    var projectFilter: Set<String> = []
    var unreadOnly = false
    var groupMode: String?
    var sortMode: String?
    var sidebarWidth: CGFloat?
    var expandedBacklogs: Set<String> = []
    var collapsedSchedules: Set<String> = []
    var collapsedForks: Set<String> = []
    var expandedForks: Set<String> = []

    // Back/forward can contain inspector and live pane handles. Restore those
    // only for this run; tab persistence belongs to the browser registry.
    var navigation = NavigationHistory()
    var browserTab: UUID?
    var browserSplit: BrowserSplit.Snapshot?
    var boardSearch = ""

    private enum CodingKeys: CodingKey {
        case selection, columns, zoomed, shellDrawerVisible, layout, fraction, boardProject, collapsed, unreadOnly
        case groupMode, sortMode, sidebarWidth, expandedBacklogs, collapsedSchedules, collapsedForks, expandedForks
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selection = try c.decodeIfPresent(SpacePane.self, forKey: .selection)
        columns = try c.decodeIfPresent([SpacePane].self, forKey: .columns)
        zoomed = try c.decodeIfPresent(Bool.self, forKey: .zoomed)
        shellDrawerVisible = try c.decodeIfPresent(Bool.self, forKey: .shellDrawerVisible) ?? false
        layout = try c.decodeIfPresent(SpaceLayout.self, forKey: .layout) ?? SpaceLayout()
        fraction = try c.decodeIfPresent(CGFloat.self, forKey: .fraction) ?? 0.5
        boardProject = try c.decodeIfPresent(String.self, forKey: .boardProject)
        collapsed = try c.decodeIfPresent(Set<String>.self, forKey: .collapsed) ?? []
        unreadOnly = try c.decodeIfPresent(Bool.self, forKey: .unreadOnly) ?? false
        groupMode = try c.decodeIfPresent(String.self, forKey: .groupMode)
        sortMode = try c.decodeIfPresent(String.self, forKey: .sortMode)
        sidebarWidth = try c.decodeIfPresent(CGFloat.self, forKey: .sidebarWidth)
        expandedBacklogs = try c.decodeIfPresent(Set<String>.self, forKey: .expandedBacklogs) ?? []
        collapsedSchedules = try c.decodeIfPresent(Set<String>.self, forKey: .collapsedSchedules) ?? []
        collapsedForks = try c.decodeIfPresent(Set<String>.self, forKey: .collapsedForks) ?? []
        expandedForks = try c.decodeIfPresent(Set<String>.self, forKey: .expandedForks) ?? []
    }
}

final class SpacePresentations {
    private let defaults: UserDefaults
    private var cache: [UUID: SpacePresentation] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ id: UUID) -> String { "PCodeSpace.v1.\(id.uuidString)" }

    subscript(id: UUID) -> SpacePresentation? {
        get {
            if let value = cache[id] { return value }
            guard let data = defaults.data(forKey: key(id)) else { return nil }
            let value = try? JSONDecoder().decode(SpacePresentation.self, from: data)
            cache[id] = value
            return value
        }
        set {
            cache[id] = newValue
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: key(id))
            } else if newValue == nil {
                defaults.removeObject(forKey: key(id))
            }
        }
    }
}

extension Workspace {
    /// Unlike registry.activeSpaceID (the last key window), this value belongs
    /// to the presentation and stays put when a different window becomes key.
    var activeSpaceID: UUID {
        presentedSpaceID ?? MainActor.assumeIsolated { browserRegistry.activeSpaceID }
    }

    var activeSpace: Space {
        MainActor.assumeIsolated {
            browserRegistry.spaces.first { $0.id == activeSpaceID } ?? browserRegistry.activeSpace
        }
    }

    func includesProject(_ path: String) -> Bool {
        MainActor.assumeIsolated { activeSpace.includesProject(path) }
    }

    func spaceUnreadCount(_ id: UUID) -> Int {
        MainActor.assumeIsolated {
            guard let space = browserRegistry.spaces.first(where: { $0.id == id }) else { return 0 }
            if space.projectScope == .all { return unreadCount }
            return sidebarList.allProjectGroups.reduce(0) { $0 + (space.includesProject($1.path) ? $1.unreadCount(resources.readState.unseenIDs) : 0) }
        }
    }

    func updateProjectScope(_ scope: ProjectScope, in id: UUID) {
        MainActor.assumeIsolated {
            browserRegistry.updateSpace(id) { $0.projectScope = scope }
            for workspace in presentations where workspace.activeSpaceID == id { workspace.reconcileSpaceMembership() }
        }
    }

    func addProject(_ path: String, toSpace id: UUID) {
        MainActor.assumeIsolated {
            guard var scope = browserRegistry.spaces.first(where: { $0.id == id })?.projectScope else { return }
            scope.add(path)
            updateProjectScope(scope, in: id)
        }
    }

    func moveProject(_ path: String, toSpace id: UUID) {
        MainActor.assumeIsolated {
            guard activeSpaceID != id, browserRegistry.spaces.contains(where: { $0.id == id }) else { return }
            addProject(path, toSpace: id)
            removeProjectFromSpace(path)
        }
    }

    func removeProjectFromSpace(_ path: String) {
        var scope = activeSpace.projectScope
        scope.remove(path)
        updateProjectScope(scope, in: activeSpaceID)
    }

    func reconcileSpaceMembership() {
        MainActor.assumeIsolated { closeRunningGrid(showingSessions: false) }
        sidebarList.setProjectFilter(sidebarList.projectFilter.filter(includesProject))
        sidebarList.publishPages()
        if let project = boardProjectPath, !includesProject(project) { boardProjectPath = nil; boardSearch = "" }
        if sessionSplit.isSplit {
            sessionSplit.retain { id in panes.contains { $0.id == id && includesProject(projectPath(for: $0)) } }
        }
        if let pane = selectedPane, !includesProject(projectPath(for: pane)) {
            pane.composer.saveDrafts()
            windowStoppedViewing()
            if let next = splitPanes.first(where: { includesProject(projectPath(for: $0)) }) {
                // The rest of the split still belongs here: carry on from the next column.
                selected = next.id
                sessionSplit.remove(pane.id)
                selectedMaybeSeen()
            } else {
                selected = nil
                restoreSpacePanes(nil)
            }
        }
        MainActor.assumeIsolated {
            browser.reconcileSplit()
            if let path = browser.presentation.focusStore?.projectPath, !includesProject(path) { browser.presentation.focusStore = nil }
            if sessionSearch.isActive { endSessionSearch() }
        }
        syncOcclusion()
    }

    /// Interactive navigation only. Background events update the shared index,
    /// never the membership or the active Space. A project explicitly opened
    /// from All Spaces that has no remaining home rejoins the current Space.
    @discardableResult
    func revealProject(_ path: String) -> Workspace {
        guard !path.isEmpty, !includesProject(path) else { return self }
        return MainActor.assumeIsolated {
            if let open = presentations.first(where: { $0.includesProject(path) }) {
                WorkspaceController.focus(open)
                return open
            }
            if let space = browserRegistry.spaces.first(where: { $0.includesProject(path) }) {
                return switchSpace(space.id)
            }
            addProject(path, toSpace: activeSpaceID)
            return self
        }
    }

    /// Resolve from the resource, not the most recently focused window. A
    /// saved Peek of a session already on screen cannot claim its live view.
    func presentation(for pane: SessionPane) -> Workspace {
        let windows = presentations
        if let owner = windows.first(where: {
            $0.selected == pane.id || $0.holdsSession(pane.id)
        }) { return owner }
        return MainActor.assumeIsolated {
            windows.first { workspace in
                workspace.browser.presentation.focusStore === pane.browserStore
                    || workspace.browser.presentation.splitStoreIDs.contains(pane.browserStore.storeID)
                    || workspace.peek.target?.paneID == pane.id
            } ?? self
        }
    }

    func otherOwner(of pane: SessionPane) -> Workspace? {
        let owner = presentation(for: pane)
        return owner === self ? nil : owner
    }

    func destination(for sessionID: String, project: String) -> Workspace {
        if let pane = panes.first(where: { $0.sessionID == sessionID }), let owner = otherOwner(of: pane) {
            MainActor.assumeIsolated { WorkspaceController.focus(owner) }
            return owner
        }
        return revealProject(project)
    }

    func openSpaceInNewWindow(_ id: UUID) {
        MainActor.assumeIsolated { WorkspaceController.openSpace(id, from: self) }
    }

    func switchToPreviousSpace() {
        MainActor.assumeIsolated {
            let previous = browserRegistry.spaces.first { $0.id == previousSpaceID && $0.id != activeSpaceID }
            if let target = previous ?? browserRegistry.adjacentSpace(-1, from: activeSpaceID) { switchSpace(target.id) }
        }
    }

    @discardableResult
    func switchSpace(_ id: UUID) -> Workspace {
        MainActor.assumeIsolated {
            guard browserRegistry.spaces.contains(where: { $0.id == id }) else { return self }
            if let owner = presentations.first(where: { $0 !== self && $0.presentedSpaceID == id }) {
                owner.previousSpaceID = activeSpaceID
                WorkspaceController.focus(owner)
                return owner
            }
            if presentedSpaceID != id { activateSpace(id) }
            return self
        }
    }

    func saveSpacePresentation() {
        guard let id = presentedSpaceID, !restoringSpace, !waitingForSceneRestore, !restarting else { return }
        var state = SpacePresentation()
        // The running grid is a passing view: what it was opened over is what comes back.
        let split = runningGrid?.returnSplit ?? sessionSplit
        let savedPanes = split.paneIDs.compactMap { id in panes.first { $0.id == id } }
        state.selection = (savedPanes.first { $0.id == split.focusedPaneID } ?? selectedPane).map(SpacePane.init)
        if split.isSplit {
            state.columns = savedPanes.map(SpacePane.init)
            state.zoomed = split.zoomed
        }
        state.shellDrawerVisible = shellDrawerVisible
        state.layout = spaceLayout
        state.fraction = spaceFraction
        state.boardProject = boardProjectPath
        state.boardSearch = boardSearch
        state.collapsed = sidebarList.collapsedFolders
        state.hideInactiveProjects = sidebarList.hideInactiveProjects
        state.projectFilter = sidebarList.projectFilter
        state.expandedBacklogs = expandedBacklogFolders
        state.collapsedSchedules = collapsedScheduleFolders
        state.collapsedForks = sidebarList.collapsedForkParents
        state.expandedForks = sidebarList.expandedActiveForkParents
        state.unreadOnly = sidebarList.unreadFilterOn
        state.sidebarWidth = sidebarWidth
        state.groupMode = sidebarList.groupMode.rawValue
        state.sortMode = sidebarList.sortMode.rawValue
        state.navigation = navigator.history
        MainActor.assumeIsolated {
            state.browserTab = browser.presentation.focusStore?.activeTabID
            if state.layout.contains(.browser) { state.browserSplit = browser.presentation.split.snapshot }
        }
        resources.spacePresentations[id] = state
    }

    /// This is also the switch-away path. Releasing the presentation must not
    /// call close(pane), tear down a tab, or start a second session watcher.
    func detachSpacePresentation() {
        saveSpacePresentation()
        MainActor.assumeIsolated {
            endSessionSearch()
            peek.dismiss(restoreFocus: false)
            releaseConductor()
            if browser.presentation.isPoppedOut { browser.dock() }
            browser.palette = nil
            commandPalette = nil
        }
        navigator.supersede()
        cancelPendingSelection()
        windowStoppedViewing()
        selectedPane?.composer.saveDrafts()
        runningGrid = nil
        selected = nil
        shellDrawerVisible = false
        boardProjectPath = nil
        // The primary controller outlives its closed window. Unmount its
        // browser and shell before another window can present their Space.
        spaceLayout = SpaceLayout()
        // Clear connected focus only once hidden: nil means display the standalone page.
        browser.presentation.focusStore = nil
        linkLayoutReturn = nil
        showingQuickAddTask = false
        showingDirectoryPicker = false
        previousSpaceID = presentedSpaceID
        presentedSpaceID = nil
        waitingForSceneRestore = false
        syncOcclusion()
        MainActor.assumeIsolated { browserRegistry.globalBrowserVisibilityDidChange() }
    }

    /// The window manager calls this for the first presentation as well as a
    /// switch. The initial pane selection waits until the single restore pass
    /// has checked open sessions and reconnected their live hosts.
    func activateSpace(_ id: UUID) {
        MainActor.assumeIsolated {
            guard browserRegistry.spaces.contains(where: { $0.id == id }) else { return }
            if presentedSpaceID != nil { detachSpacePresentation() }
            restoringSpace = true
            defer { restoringSpace = false }
            presentedSpaceID = id
            browserRegistry.selectSpace(id)
            let saved = resources.spacePresentations[id]
            let state = saved ?? SpacePresentation()
            navigator.history = state.navigation
            if saved != nil || previousSpaceID != nil {
                sidebarList.collapsedFolders = state.collapsed
            }
            sidebarList.hideInactiveProjects = state.hideInactiveProjects
            sidebarList.projectFilter = state.projectFilter // Its page is published below.
            sidebarList.collapsedForkParents = state.collapsedForks
            sidebarList.expandedActiveForkParents = state.expandedForks
            expandedBacklogFolders = state.expandedBacklogs
            collapsedScheduleFolders = state.collapsedSchedules
            sidebarList.unreadFilterOn = state.unreadOnly
            if let mode = state.groupMode.flatMap(SidebarGroupMode.init(rawValue:)), mode != sidebarList.groupMode {
                sidebarList.groupMode = mode // didSet republishes history.
            } else {
                sidebarList.publishPages()
            }
            if let mode = state.sortMode.flatMap(SidebarSortMode.init(rawValue:)) { sidebarList.sortMode = mode }
            if let width = state.sidebarWidth { sidebarWidth = width }
            boardProjectPath = state.boardProject.flatMap { includesProject($0) ? $0 : nil }
            boardSearch = state.boardSearch
            var layout = state.layout
            if !TaskBoardVisibility.shared.enabled { layout.remove(.board) }
            spaceLayout = layout
            shellDrawerVisible = state.shellDrawerVisible && !layout.visible.contains(.terminal)
            spaceFraction = min(0.95, max(0.05, state.fraction))
            browser.applySpaceSelection()
            if layout.contains(.browser), let split = state.browserSplit,
               let focused = browser.presentation.split.restore(split, isAvailable: { browser.splitTab($0) != nil }) {
                browser.focusSplitTab(focused)
                if layout.visible.contains(.browser) { browser.syncSplit() }
            } else if let tab = state.browserTab {
                browser.focusSplitTab(tab)
            }
            waitingForSceneRestore = !hasRestored || resources.restoring
            if !waitingForSceneRestore { restoreSpacePanes(saved) }
            browserRegistry.globalBrowserVisibilityDidChange()
            WorkspaceController.spaceDidChange(in: self)
        }
    }

    /// Reserve explicit selections, secondary panes and pinned terminals for
    /// their Spaces before assigning any window an unclaimed fallback session.
    func restorePresentations(legacySelectionID: String?) {
        let pending = presentations.filter(\.waitingForSceneRestore)
        let saved = pending.map { resources.spacePresentations[$0.activeSpaceID] }
        let reserved = saved.compactMap { $0 }.flatMap(\.paneReferences)
        for (workspace, state) in zip(pending, saved) {
            guard workspace.selected == nil else { workspace.waitingForSceneRestore = false; continue }
            if workspace === self, state == nil, let legacySelectionID,
               let pane = panes.first(where: { $0.sessionID == legacySelectionID }),
               !reserved.contains(where: { $0.matches(pane) }),
               includesProject(projectPath(for: pane)), otherOwner(of: pane) == nil {
                waitingForSceneRestore = false
                selected = pane.id
                ensureRestoredTerminalIfNeeded()
                syncOcclusion()
                selectedMaybeSeen()
            } else {
                workspace.restoreSpacePanes(state, reserving: reserved)
            }
        }
    }

    func restoreSpacePanes(_ state: SpacePresentation?, reserving reserved: [SpacePane] = []) {
        waitingForSceneRestore = false
        func available(_ pane: SessionPane) -> Bool {
            includesProject(projectPath(for: pane)) && otherOwner(of: pane) == nil
        }
        func resolve(_ ref: SpacePane?) -> SessionPane? {
            guard let ref else { return nil }
            if let pane = panes.first(where: ref.matches) {
                return available(pane) ? pane : nil
            }
            guard let id = ref.sessionID, let info = dormant.first(where: { $0.id == id }),
                  includesProject(info.normalizedProjectPath), resources.releasing[id] == nil else { return nil }
            return open(info, select: false)
        }
        let selection = resolve(state?.selection)
        let columns = (state?.columns ?? []).compactMap { resolve($0)?.id }
        // Without the focused session, the rest of its split comes back before anything unrelated.
        let survivor = panes.first { $0.id == columns.first }
        let preferred = selection ?? survivor ?? panes.first { pane in
            !reserved.contains(where: { $0.matches(pane) }) && available(pane)
        }
        if let pane = preferred {
            selected = pane.id
            pane.lastShownAt = Date()
        } else if let info = dormant.first(where: { info in
            !reserved.contains(where: { $0.sessionID == info.id }) && includesProject(info.normalizedProjectPath)
                && resources.releasing[info.id] == nil
        }) {
            selected = open(info, select: false)?.id
        }
        if let selected, !columns.isEmpty {
            var split = SessionSplit.restored(columns, selected: selected)
            if state?.zoomed == true { split.toggleZoom() }
            sessionSplit = split
        }
        ensureRestoredTerminalIfNeeded()
        syncOcclusion()
        selectedMaybeSeen()
        if selected == nil { launcherFocusTrigger += 1 }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window?.isKeyWindow == true, self.spaceLayout.focused == .sessions else { return }
            self.selectedPane?.focusInput()
        }
    }

    func deleteSpace(_ id: UUID) {
        MainActor.assumeIsolated {
            guard browserRegistry.spaces.count > 1,
                  let index = browserRegistry.spaces.firstIndex(where: { $0.id == id }) else { return }
            let heir = browserRegistry.spaces[index == 0 ? 1 : index - 1].id
            let owner = presentations.first { $0.activeSpaceID == id }
            browserRegistry.deleteSpace(id)
            guard !browserRegistry.spaces.contains(where: { $0.id == id }) else {
                let alert = NSAlert()
                alert.messageText = "Can’t move every tab out of this Space"
                alert.informativeText = "Finish any pending page interactions and try again."
                if let window { alert.beginSheetModal(for: window) }
                return
            }
            terminals.moveAllTabs(from: id, to: heir)
            if let owner {
                if let existing = presentations.first(where: { $0 !== owner && $0.activeSpaceID == heir }) {
                    WorkspaceController.closePresentation(owner)
                    WorkspaceController.focus(existing)
                } else {
                    owner.activateSpace(heir)
                }
            }
            resources.spacePresentations[id] = nil
        }
    }
}
