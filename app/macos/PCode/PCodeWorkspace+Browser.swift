import Combine
import Foundation

/// What this window lends its Browser, which never sees the workspace itself.
extension PCodeWorkspace {
    func makeBrowser(sharing first: PCodeWindowBrowser?) -> PCodeWindowBrowser {
        MainActor.assumeIsolated {
            let browser = PCodeWindowBrowser(
                registry: browserRegistry, host: browserHost, peek: peek, sessionSearch: sessionSearch,
                ghostty: ghostty, quickKeysWindow: ObjectIdentifier(self), sharing: first)
            browser.observeWindow(browserInputs)
            return browser
        }
    }

    @MainActor private var browserHost: PCodeWindowBrowser.Host {
        PCodeWindowBrowser.Host(
            window: { [weak self] in self?.window },
            bringForward: { [weak self] in self.map(PCodeWorkspaceController.focus) },
            layout: { [weak self] in self?.spaceLayout ?? PCodeSpaceLayout() },
            showBrowserSpace: { [weak self] in self?.spaceLayout.activate(.browser) },
            hideBrowserSpace: { [weak self] in self?.spaceLayout.remove(.browser) },
            isRestoringSpace: { [weak self] in self?.restoringSpace == true },
            hasSheet: { [weak self] in
                guard let self else { return false }
                return showingDirectoryPicker || showingQuickAddTask || editingTask != nil
            },
            closeDirectoryPicker: { [weak self] in self?.showingDirectoryPicker = false },
            conductorHasKeyboard: { [weak self] in
                guard let self else { return false }
                return isConductorFocused || isConductorSplitOverlay
            },
            canNavigate: { [weak self] direction in
                guard let self else { return false }
                return direction == .back ? canNavigateBack : canNavigateForward
            },
            navigate: { [weak self] direction in
                if direction == .back { self?.navigateBack() } else { self?.navigateForward() }
            },
            spaceID: { [weak self] in self?.activeSpaceID },
            space: { [weak self] in self?.activeSpace },
            switchSpace: { [weak self] in self?.switchSpace($0).browser },
            revealProject: { [weak self] in self?.revealProject($0).browser },
            windows: { [weak self] in self?.presentations.map(\.browser) ?? [] },
            panes: { [weak self] in self?.panes ?? [] },
            selectedPane: { [weak self] in self?.selectedPane },
            shownPanes: { [weak self] in
                guard let self else { return [] }
                let peeked = peek.target?.paneID.flatMap { id in self.panes.first { $0.id == id } }
                return splitPanes + [selectedPane, peeked].compactMap { $0 }
            },
            // Every window's titles come from the first one: the window that lists a session's
            // tabs may close before the list is next refreshed.
            sessionTitle: { [weak owner = serviceOwner] in owner?.displayTitle(for: $0) ?? "" },
            projectName: { [weak self] in self?.projectName(for: $0) ?? "" },
            projectPath: { [weak self] in self?.projectPath(for: $0) ?? $0.projectPath },
            projectPaths: { [weak self] in self?.sidebarList.projectGroups.map(\.path) ?? [] },
            selectSession: { [weak self] in self?.select($0) },
            focusSession: { [weak self] in
                guard let self else { return }
                guard let pane = selectedPane else { return launcherFocusTrigger += 1 }
                DispatchQueue.main.async { [weak pane] in pane?.focusInput() }
            },
            newSession: { [weak self] in self?.newSession(directory: $0, reuseDraft: false) },
            showBrowserBesideSessions: { [weak self] focus, requireSplit in
                self?.showBrowserBesideSessions(focusBrowser: focus, requireSplit: requireSplit)
            })
    }

    /// The publishers behind what Browser views read through `browserHost`. Left out: what only
    /// `shownPanes` reads, which is asked for when a tab is about to move, not to draw one.
    @MainActor private var browserInputs: [AnyPublisher<Void, Never>] {
        func changes<Value>(_ published: Published<Value>.Publisher) -> AnyPublisher<Void, Never> {
            published.dropFirst().map { _ in }.eraseToAnyPublisher()
        }
        return [
            changes($spaceLayout), changes($presentedSpaceID), changes($selected),
            changes($showingDirectoryPicker), changes($showingQuickAddTask), changes($editingTask),
            changes(resources.$panes), changes(sessionSearch.$isActive),
            // Opening and closing only: a Peek moving between rows draws nothing here.
            peek.$target.map { $0 != nil }.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            // Tabs, Spaces and, through them, the names of the sessions they belong to.
            browserRegistry.objectWillChange.eraseToAnyPublisher(),
            // Session titles and the projects listed for a new one.
            resources.sessionHistory.objectWillChange.eraseToAnyPublisher(),
            // Which sessions are listed, and so which projects, follows the sidebar's view.
            changes(sidebarList.$groupMode), changes(sidebarList.$sortMode),
            // Where Back and Forward can still go.
            navigator.objectWillChange.eraseToAnyPublisher(), conductor.objectWillChange.eraseToAnyPublisher(),
            changes(resources.$dormant),
            // Its own subscribers apply the change first, as the workspace's does.
            PCodeProfileStore.shared.$config.dropFirst().receive(on: DispatchQueue.main).map { _ in }.eraseToAnyPublisher(),
        ]
    }
}
