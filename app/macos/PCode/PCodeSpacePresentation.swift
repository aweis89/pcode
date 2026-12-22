import AppKit
import Foundation

/// A reference to a pane, not another copy of a running process. The pane ID
/// lives only in memory. A sessionless draft can reconnect to its existing host.
struct PCodeSpacePane: Codable, Equatable {
    let sessionID: String?
    let hostID: String?
    var paneID: UUID?
    private enum CodingKeys: CodingKey { case sessionID, hostID }

    init(_ pane: PCodeSessionPane) {
        sessionID = pane.sessionID
        hostID = sessionID == nil ? pane.draftHostID : nil
        paneID = pane.id
    }

    func matches(_ pane: PCodeSessionPane) -> Bool {
        pane.id == paneID || (sessionID != nil && sessionID == pane.sessionID)
            || (hostID != nil && hostID == pane.composer.existingHostID)
    }
}

extension PCodeSessionPane {
    /// Use the same identifier for the open-host list and Space selection.
    var draftHostID: String? {
        guard sessionID == nil else { return nil }
        return composer.hostID ?? hostID ?? composer.existingHostID
    }
}

/// The part of a presentation that can be recreated without a window. Never
/// persist searches, page titles, draft text or live view references here.
struct PCodeSpacePresentation: Codable {
    var selection: PCodeSpacePane?
    /// Every session of a side by side split, `selection` included, left to right.
    var columns: [PCodeSpacePane]?
    var columnWeights: [CGFloat]?
    var terminal: PCodeSpacePane?
    var paneReferences: [PCodeSpacePane] { [selection, terminal].compactMap { $0 } + (columns ?? []) }
    var sessionIDs: [String] { paneReferences.compactMap(\.sessionID) }
    var layout = PCodeSpaceLayout()
    var fraction: CGFloat = 0.5
    var boardProject: String?
    var collapsed: Set<String> = []
    // Like the sidebar filter itself, this survives switching Spaces, not a restart.
    var hideInactiveProjects = false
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
    var navigation = PCodeNavigationHistory()
    var browserTab: UUID?
    var browserSplit: PCodeBrowserSplit.Snapshot?
    var boardSearch = ""

    private enum CodingKeys: CodingKey {
        case selection, columns, columnWeights, terminal, layout, fraction, boardProject, collapsed, unreadOnly
        case groupMode, sortMode, sidebarWidth, expandedBacklogs, collapsedSchedules, collapsedForks, expandedForks
    }
}

final class PCodeSpacePresentations {
    private let defaults: UserDefaults
    private var cache: [UUID: PCodeSpacePresentation] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ id: UUID) -> String { "PCodeSpace.v1.\(id.uuidString)" }

    subscript(id: UUID) -> PCodeSpacePresentation? {
        get {
            if let value = cache[id] { return value }
            guard let data = defaults.data(forKey: key(id)) else { return nil }
            let value = try? JSONDecoder().decode(PCodeSpacePresentation.self, from: data)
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

extension PCodeWorkspace {
    /// Unlike registry.activeSpaceID (the last key window), this value belongs
    /// to the presentation and stays put when a different window becomes key.
    var activeSpaceID: UUID {
        presentedSpaceID ?? MainActor.assumeIsolated { browserRegistry.activeSpaceID }
    }

    var activeSpace: PCodeSpace {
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
            return allProjectGroups.reduce(0) { $0 + (space.includesProject($1.path) ? $1.unreadCount(resources.readState.unseenIDs) : 0) }
        }
    }

    func updateProjectScope(_ scope: PCodeProjectScope, in id: UUID) {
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
        if sidebarHistoryLimit > 0 { resources.sessionHistory.publishPages() }
        if let project = boardProjectPath, !includesProject(project) { boardProjectPath = nil; boardSearch = "" }
        if let id = terminals.pinnedID, !panes.contains(where: { $0.id == id && includesProject(projectPath(for: $0)) }) {
            terminals.pinnedID = nil
        }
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
            reconcileGlobalBrowserSplit()
            if let path = globalBrowser.focusStore?.projectPath, !includesProject(path) { globalBrowser.focusStore = nil }
            if sessionSearch.isActive { endSessionSearch() }
        }
        syncOcclusion()
    }

    /// Interactive navigation only. Background events update the shared index,
    /// never the membership or the active Space. A project explicitly opened
    /// from All Spaces that has no remaining home rejoins the current Space.
    @discardableResult
    func revealProject(_ path: String) -> PCodeWorkspace {
        guard !path.isEmpty, !includesProject(path) else { return self }
        return MainActor.assumeIsolated {
            if let open = presentations.first(where: { $0.includesProject(path) }) {
                PCodeWorkspaceController.focus(open)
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
    func presentation(for pane: PCodeSessionPane) -> PCodeWorkspace {
        let windows = presentations
        if let owner = windows.first(where: {
            $0.selected == pane.id || $0.sessionSplit.contains(pane.id) || $0.terminals.pinnedID == pane.id
        }) { return owner }
        return MainActor.assumeIsolated {
            windows.first { workspace in
                workspace.globalBrowser.focusStore === pane.browserStore
                    || workspace.globalBrowser.splitStoreIDs.contains(pane.browserStore.storeID)
                    || workspace.peek.target?.paneID == pane.id
            } ?? self
        }
    }

    func otherOwner(of pane: PCodeSessionPane) -> PCodeWorkspace? {
        let owner = presentation(for: pane)
        return owner === self ? nil : owner
    }

    /// Check the unfiltered reference before activating or splitting: an
    /// empty Terminal surface is not a substitute for following its owner.
    func focusOtherTerminalOwner(of pane: PCodeSessionPane? = nil) -> Bool {
        guard let pane = pane ?? panes.first(where: { $0.id == terminals.pinnedID }) ?? selectedPane,
              let owner = otherOwner(of: pane) else { return false }
        MainActor.assumeIsolated { PCodeWorkspaceController.focus(owner) }
        return true
    }

    func destination(for sessionID: String, project: String) -> PCodeWorkspace {
        if let pane = panes.first(where: { $0.sessionID == sessionID }), let owner = otherOwner(of: pane) {
            MainActor.assumeIsolated { PCodeWorkspaceController.focus(owner) }
            return owner
        }
        return revealProject(project)
    }

    func openSpaceInNewWindow(_ id: UUID) {
        MainActor.assumeIsolated { PCodeWorkspaceController.openSpace(id, from: self) }
    }

    func switchToPreviousSpace() {
        MainActor.assumeIsolated {
            let previous = browserRegistry.spaces.first { $0.id == previousSpaceID && $0.id != activeSpaceID }
            if let target = previous ?? browserRegistry.adjacentSpace(-1, from: activeSpaceID) { switchSpace(target.id) }
        }
    }

    @discardableResult
    func switchSpace(_ id: UUID) -> PCodeWorkspace {
        MainActor.assumeIsolated {
            guard browserRegistry.spaces.contains(where: { $0.id == id }) else { return self }
            if let owner = presentations.first(where: { $0 !== self && $0.presentedSpaceID == id }) {
                owner.previousSpaceID = activeSpaceID
                PCodeWorkspaceController.focus(owner)
                return owner
            }
            if presentedSpaceID != id { activateSpace(id) }
            return self
        }
    }

    func saveSpacePresentation() {
        guard let id = presentedSpaceID, !restoringSpace, !waitingForSceneRestore, !restarting else { return }
        var state = PCodeSpacePresentation()
        state.selection = selectedPane.map(PCodeSpacePane.init)
        if sessionSplit.isSplit {
            let columns = sessionSplit.columns.compactMap { column in
                panes.first { $0.id == column.paneID }.map { (pane: PCodeSpacePane($0), weight: column.weight) }
            }
            state.columns = columns.map(\.pane)
            state.columnWeights = columns.map(\.weight)
        }
        state.terminal = terminals.pinnedID.flatMap { pin in panes.first { $0.id == pin }.map(PCodeSpacePane.init) }
        state.layout = spaceLayout
        state.fraction = spaceFraction
        state.boardProject = boardProjectPath
        state.boardSearch = boardSearch
        state.collapsed = collapsedFolders
        state.hideInactiveProjects = hideInactiveProjects
        state.expandedBacklogs = expandedBacklogFolders
        state.collapsedSchedules = collapsedScheduleFolders
        state.collapsedForks = collapsedForkParents
        state.expandedForks = expandedActiveForkParents
        state.unreadOnly = unreadFilterOn
        state.sidebarWidth = sidebarWidth
        state.groupMode = sidebarGroupMode.rawValue
        state.sortMode = sidebarSortMode.rawValue
        state.navigation = navigator.history
        MainActor.assumeIsolated {
            state.browserTab = globalBrowser.focusStore?.activeTabID
            if state.layout.visible.contains(.browser) { state.browserSplit = globalBrowser.split.snapshot }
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
            if globalBrowser.isPoppedOut { dockGlobalBrowser() }
            browserPalette = nil
            commandPalette = nil
        }
        navigator.supersede()
        cancelPendingSelection()
        windowStoppedViewing()
        selectedPane?.composer.saveDrafts()
        selected = nil
        terminals.pinnedID = nil
        boardProjectPath = nil
        // The primary controller outlives its closed window. Unmount its
        // browser and shell before another window can present their Space.
        spaceLayout = PCodeSpaceLayout()
        // Clear connected focus only once hidden: nil means display the standalone page.
        globalBrowser.focusStore = nil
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
            let state = saved ?? PCodeSpacePresentation()
            navigator.history = state.navigation
            if saved != nil || previousSpaceID != nil {
                collapsedFolders = state.collapsed
            }
            hideInactiveProjects = state.hideInactiveProjects
            collapsedForkParents = state.collapsedForks
            expandedActiveForkParents = state.expandedForks
            expandedBacklogFolders = state.expandedBacklogs
            collapsedScheduleFolders = state.collapsedSchedules
            unreadFilterOn = state.unreadOnly
            if let mode = state.groupMode.flatMap(PCodeSidebarGroupMode.init(rawValue:)), mode != sidebarGroupMode {
                sidebarGroupMode = mode // didSet republishes history.
            } else {
                if sidebarHistoryLimit > 0 { resources.sessionHistory.publishPages() }
            }
            if let mode = state.sortMode.flatMap(PCodeSidebarSortMode.init(rawValue:)) { sidebarSortMode = mode }
            if let width = state.sidebarWidth { sidebarWidth = width }
            boardProjectPath = state.boardProject.flatMap { includesProject($0) ? $0 : nil }
            boardSearch = state.boardSearch
            var layout = state.layout
            if !PCodeTaskBoardVisibility.shared.enabled { layout.remove(.board) }
            spaceLayout = layout
            spaceFraction = min(0.95, max(0.05, state.fraction))
            applyBrowserSpaceSelection()
            if layout.visible.contains(.browser), let split = state.browserSplit,
               let focused = globalBrowser.split.restore(split, isAvailable: { browserSplitTab($0) != nil }) {
                focusBrowserSplitTab(focused)
                syncGlobalBrowserSplit()
            } else if let tab = state.browserTab {
                focusBrowserSplitTab(tab)
            }
            waitingForSceneRestore = !hasRestored || resources.restoring
            if !waitingForSceneRestore { restoreSpacePanes(saved) }
            browserRegistry.globalBrowserVisibilityDidChange()
            PCodeWorkspaceController.spaceDidChange(in: self)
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
                syncOcclusion()
                selectedMaybeSeen()
            } else {
                workspace.restoreSpacePanes(state, reserving: reserved)
            }
        }
    }

    func restoreSpacePanes(_ state: PCodeSpacePresentation?, reserving reserved: [PCodeSpacePane] = []) {
        waitingForSceneRestore = false
        func available(_ pane: PCodeSessionPane) -> Bool {
            includesProject(projectPath(for: pane)) && otherOwner(of: pane) == nil
        }
        func resolve(_ ref: PCodeSpacePane?) -> PCodeSessionPane? {
            guard let ref else { return nil }
            if let pane = panes.first(where: ref.matches) {
                return available(pane) ? pane : nil
            }
            guard let id = ref.sessionID, let info = dormant.first(where: { $0.id == id }),
                  includesProject(info.normalizedProjectPath), resources.releasing[id] == nil else { return nil }
            return open(info, select: false)
        }
        let selection = resolve(state?.selection)
        let weights = state?.columnWeights ?? []
        let columns = (state?.columns ?? []).enumerated().compactMap { index, ref in
            resolve(ref).map { (paneID: $0.id, weight: weights.indices.contains(index) ? weights[index] : 1) }
        }
        // Without the focused session, the rest of its split comes back before anything unrelated.
        let survivor = panes.first { $0.id == columns.first?.paneID }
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
        if let selected, !columns.isEmpty { sessionSplit = .restored(columns, selected: selected) }
        terminals.pinnedID = resolve(state?.terminal)?.id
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
            if let owner {
                if let existing = presentations.first(where: { $0 !== owner && $0.activeSpaceID == heir }) {
                    PCodeWorkspaceController.closePresentation(owner)
                    PCodeWorkspaceController.focus(existing)
                } else {
                    owner.activateSpace(heir)
                }
            }
            resources.spacePresentations[id] = nil
        }
    }
}
