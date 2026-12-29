import AppKit
import Combine
import SwiftUI

// MARK: - Global Conductor

/// Conductor orchestration: the app-wide conversation (`Resources.conductorPane`), which
/// window presents it (`claimConductor`), and this window's presentation of it
/// (`conductor`, a `ConductorPresentation`): showing, docking, popping out, scope,
/// profile switches and prompts sent from elsewhere in the app.
extension Workspace {
    /// Persistent global Conductor pane (kept outside `panes` so it never lists in the sidebar).
    /// Even a hidden docked card stays mounted. Only its presenter may expose
    /// the pane to SwiftUI. The conversation itself survives a window close.
    private(set) var conductorPane: SessionPane? {
        get { resources.conductorPresenter === self ? resources.conductorPane : nil }
        set {
            resources.conductorPane = newValue
            syncKeepAwake()
        }
    }
    private var conductorHost: Workspace { resources.conductorPresenter ?? serviceOwner }

    @MainActor
    private func claimConductor() {
        guard resources.conductorPresenter !== self else { return }
        resources.conductorPresenter?.releaseConductor()
        resources.conductorPresenter = self
        resources.objectWillChange.send()
    }

    @MainActor
    func releaseConductor() {
        guard resources.conductorPresenter === self else { return }
        dismissConductor(recordHistory: false)
        if let controller = conductor.windowController {
            conductor.windowController = nil
            controller.closeProgrammatically()
        }
        conductor.isPoppedOut = false
        resources.conductorPresenter = nil
        // Through the resources, as `claimConductor` does: views read `conductorPane` from there.
        resources.objectWillChange.send()
    }

    /// Active profile ID for Conductor, falling back to Default if the saved profile no longer exists.
    @MainActor
    func effectiveConductorProfileID(profileStore: ProfileStore = .shared) -> UUID {
        profileStore.profile(id: conductorProfileID)?.id ?? Profile.defaultID
    }

    /// Sidebar project groups belonging to Conductor's active profile.
    @MainActor
    func conductorProjectGroups(profileStore: ProfileStore = .shared) -> [ProjectGroup] {
        Conductor.filterProjects(
            sidebarList.projectGroups,
            forProfile: conductorProfileID,
            profileStore: profileStore
        )
    }

    /// Sidebar project groups belonging to Conductor's active profile (using the shared profile store).
    @MainActor
    var conductorProjectGroups: [ProjectGroup] {
        conductorProjectGroups(profileStore: .shared)
    }

    /// Normalized path of the active project for Conductor within its selected profile, if any.
    @MainActor
    func conductorFocusedProjectPath(profileStore: ProfileStore = .shared) -> String? {
        conductorFocusedProjectPath(in: conductorProjectGroups(profileStore: profileStore))
    }

    /// `conductorFocusedProjectPath` among already-built Conductor project `groups`.
    @MainActor
    private func conductorFocusedProjectPath(in groups: [ProjectGroup]) -> String? {
        Conductor.resolveFocusedProject(
            eligible: groups,
            explicitPath: conductor.selectedProjectPath,
            selectedPanePath: selectedPane.map { projectPath(for: $0) },
            boardPath: showingBoard ? effectiveBoardProjectPath : nil
        )
    }

    /// Normalized path of the currently focused project in Conductor's active profile, if any.
    @MainActor
    var conductorFocusedProjectPath: String? {
        conductorFocusedProjectPath(profileStore: .shared)
    }

    /// Display name of the currently focused project in Conductor's active profile, if any.
    @MainActor
    func conductorFocusedProjectName(profileStore: ProfileStore = .shared) -> String? {
        let groups = conductorProjectGroups(profileStore: profileStore)
        return Self.conductorProjectName(
            path: conductorFocusedProjectPath(in: groups),
            in: groups,
            profileName: { profileStore.profile(id: $0)?.name })
    }

    /// Display name for a Conductor project `path`: its group's name, else centralized project display name.
    static func conductorProjectName(
        path: String?,
        in groups: [ProjectGroup],
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if let group = groups.first(where: { $0.path == path }) {
            return group.name
        }
        return ProjectGroup.displayName(forPath: path, profileName: profileName)
    }

    /// Conductor's projects, focused project and scoped fleet counts from a single
    /// `conductorProjectGroups` build, for views that would otherwise build it repeatedly.
    @MainActor
    func conductorScopeSnapshot(profileStore: ProfileStore = .shared) -> ConductorScopeSnapshot {
        let groups = conductorProjectGroups(profileStore: profileStore)
        let path = conductorFocusedProjectPath(in: groups)
        let isProjectScope = conductor.scope == .currentProject
        return ConductorScopeSnapshot(
            projects: groups,
            focusedProjectPath: path,
            focusedProjectName: Self.conductorProjectName(
                path: path,
                in: groups,
                profileName: { profileStore.profile(id: $0)?.name }),
            isProjectScope: isProjectScope,
            fleet: .capture(from: self, groups: groups, projectPath: isProjectScope ? path : nil)
        )
    }

    /// Display name of the currently focused project in Conductor's active profile, if any.
    @MainActor
    var conductorFocusedProjectName: String? {
        conductorFocusedProjectName(profileStore: .shared)
    }

    var isConductorRunning: Bool {
        resources.conductorPane?.activity == .running || resources.conductorPane?.composer.isBusy == true
    }

    func setConductorScope(_ scope: ConductorScope) {
        if scope == .all {
            conductor.selectedProjectPath = nil
        }
        conductor.scope = scope
        Conductor.saveScope(scope)
    }

    /// Scope Conductor to a specific project path, or `nil` for all projects in the active profile.
    @MainActor
    func selectConductorProject(_ path: String?, recordHistory: Bool = true) {
        if recordHistory, conductor.isShowing,
           path.map(Paths.normalize) != conductor.selectedProjectPath || (path == nil && conductor.scope != .all) {
            leaveNavigationLocation()
        }
        if let raw = path, !raw.isEmpty {
            conductor.selectedProjectPath = Paths.normalize(raw)
            setConductorScope(.currentProject)
        } else {
            conductor.selectedProjectPath = nil
            setConductorScope(.all)
        }
    }

    /// Normalized path of the project currently displayed in the main window (the open Board's
    /// project when visible, otherwise the selected session pane's project).
    var activeWindowProjectPath: String? {
        Conductor.resolveActiveWindowProject(
            showingBoard: showingBoard,
            boardPath: showingBoard ? effectiveBoardProjectPath : nil,
            selectedPanePath: selectedPane.map { projectPath(for: $0) }
        )
    }

    /// Open Conductor pre-scoped to `projectPath` and its resolved account profile.
    @MainActor
    func openConductor(forProject projectPath: String) {
        let normalized = Paths.normalize(projectPath)
        guard !normalized.isEmpty else {
            showConductor(followActiveProject: true)
            return
        }
        ProfileStore.shared.reload()
        let targetProfileID = ProfileStore.shared.profile(forProject: normalized).id
        let switching = targetProfileID != conductorProfileID
        if switching { setConductorProfile(targetProfileID, recordHistory: true) }
        selectConductorProject(normalized, recordHistory: !switching)
        showConductor()
    }

    @MainActor
    func setConductorProfile(_ profileID: UUID, recordHistory: Bool = false) {
        let resolved = ProfileStore.shared.profile(id: profileID)?.id ?? Profile.defaultID
        guard resolved != conductorProfileID else { return }
        claimConductor()
        if recordHistory && conductor.isShowing { leaveNavigationLocation() }
        conductorProfileID = resolved
        Conductor.saveProfileID(resolved)
        conductor.selectedProjectPath = nil
        let nextScope = Conductor.resolveScopeAfterProfileSwitch(
            currentScope: conductor.scope,
            activeWindowProjectPath: activeWindowProjectPath,
            targetProfileID: resolved,
            config: ProfileStore.shared.config
        )
        if nextScope != conductor.scope {
            setConductorScope(nextScope)
        }
        resources.conductorProfileSwitchGeneration &+= 1
        let generation = resources.conductorProfileSwitchGeneration
        resources.conductorPendingStopSessionID = nil

        let hadPaneOrVisible = conductorPane != nil || conductor.isShowing || conductor.isPoppedOut
        if let existing = conductorPane {
            let oldHostID = existing.hostID ?? existing.launchHostID
            let oldSessionID = existing.sessionID
            existing.composer.stop()
            resources.conductorCancellable = nil
            conductorPane = nil

            if let oldSessionID, !oldSessionID.isEmpty {
                resources.conductorStoppingSessionIDs.insert(oldSessionID)
            }
            if oldHostID != nil || oldSessionID != nil {
                DispatchQueue.global(qos: .userInitiated).async { [weak owner = serviceOwner] in
                    let pids = Self.stopHost(hostID: oldHostID, sessionID: oldSessionID)
                    let deadline = Date().addingTimeInterval(5)
                    while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
                        usleep(50_000)
                    }
                    guard let oldSessionID, !oldSessionID.isEmpty else { return }
                    DispatchQueue.main.async { [weak owner] in
                        guard let self = owner?.conductorHost else { return }
                        self.resources.conductorStoppingSessionIDs.remove(oldSessionID)
                        if self.resources.conductorPendingStopSessionID == oldSessionID {
                            self.resources.conductorPendingStopSessionID = nil
                        }
                        let waiters = self.resources.conductorStopWaiters.removeValue(forKey: oldSessionID) ?? []
                        for waiter in waiters { waiter() }
                    }
                }
            }
        }
        guard hadPaneOrVisible else { return }

        let activateFreshPane: () -> Void = { [weak owner = serviceOwner] in
            guard let self = owner?.resources.conductorPresenter,
                  self.resources.conductorProfileSwitchGeneration == generation else { return }
            self.resources.conductorPendingStopSessionID = nil
            let fresh = self.ensureConductorPane(attachExistingHost: false)
            if self.conductor.isShowing || self.conductor.isPoppedOut {
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer.focus()
                }
            }
        }

        // Only wait for a background stop if we're switching right back to a session currently stopping.
        if let nextSaved = Conductor.loadSessionID(forProfile: resolved),
           resources.conductorStoppingSessionIDs.contains(nextSaved)
        {
            resources.conductorPendingStopSessionID = nextSaved
            resources.conductorStopWaiters[nextSaved, default: []].append(activateFreshPane)
        } else {
            activateFreshPane()
        }
    }

    /// Lazily create and start the persistent global Conductor pane.
    @MainActor
    @discardableResult
    func ensureConductorPane(attachExistingHost: Bool = true) -> SessionPane {
        claimConductor()
        if let existing = conductorPane { return existing }
        let profileID = effectiveConductorProfileID()
        let directory = Conductor.ensureDirectoryExists(profileID: profileID)
        var savedSessionID = Conductor.loadSessionID(forProfile: profileID)
        if let sid = savedSessionID {
            let sessionDir = SessionInfo.root.appendingPathComponent(sid, isDirectory: true)
            let infoURL = sessionDir.appendingPathComponent("session.json", isDirectory: false)
            var validForProfile = FileManager.default.fileExists(atPath: sessionDir.path)
            if validForProfile,
               let data = try? Data(contentsOf: infoURL),
               let info = try? JSONDecoder().decode(SessionInfo.self, from: data)
            {
                validForProfile = ProfilesConfig.normalizedPath(info.workspace)
                    == ProfilesConfig.normalizedPath(directory)
            }
            if !validForProfile {
                savedSessionID = nil
                Conductor.saveSessionID(nil, forProfile: profileID)
            }
        }
        let existingHostID = attachExistingHost
            ? savedSessionID.flatMap { sid in
                SessionInfo.liveHostTarget(forSessionID: sid)?.hostID
            }
            : nil
        let launchHostID = existingHostID ?? Self.newHostID()
        let seed = Conductor.makeSeed(profileID: profileID)
        let session = ComposerSession(
            directory: directory,
            resumeSessionID: savedSessionID,
            launchHostID: launchHostID,
            existingHostID: existingHostID,
            projectPath: nil,
            seed: seed,
            isConductor: true,
            conductorProfileID: profileID
        )
        let pane = SessionPane(
            composer: session,
            directory: directory,
            projectPath: nil,
            sessionID: savedSessionID,
            restoringHost: existingHostID != nil
        )
        pane.launchHostID = launchHostID
        session.onSessionReported = { [weak pane] sessionID, hostID in
            if let hostID, !hostID.isEmpty {
                pane?.hostID = hostID
                pane?.lastHostID = hostID
            }
            if let sessionID, !sessionID.isEmpty {
                pane?.sessionID = sessionID
                Conductor.saveSessionID(sessionID, forProfile: profileID)
            }
        }
        session.onConversationReset = { [weak pane, weak session] in
            Conductor.saveSessionID(nil, forProfile: profileID)
            if let pane, let session, !session.hasSentInput {
                pane.resetToBlank()
            } else {
                pane?.sessionID = nil
            }
        }
        session.onCloseRequested = { [weak owner = serviceOwner] in
            Task { @MainActor [weak owner] in
                owner?.conductorHost.dismissConductor()
            }
        }
        // The docked card stays mounted off-screen while hidden; hold focus requests until
        // it is showing (or popped out) rather than focusing an invisible composer.
        session.canTakeFocus = { [weak owner = serviceOwner] in
            guard let self = owner?.conductorHost else { return false }
            return MainActor.assumeIsolated { self.conductor.isShowing || self.conductor.isPoppedOut }
        }
        session.onEscape = { [weak owner = serviceOwner] in
            guard let self = owner?.conductorHost else { return false }
            return MainActor.assumeIsolated {
                guard self.canDismissConductorOnEscape(
                    in: self.window,
                    isOverlay: self.isConductorSplitOverlay,
                    requireConductorFocus: false
                ) else { return false }
                self.dismissConductor()
                return true
            }
        }
        session.conductorContextProvider = { [weak owner = serviceOwner] in
            guard let self = owner?.conductorHost else { return [:] }
            return MainActor.assumeIsolated {
                ConductorWorkspaceRPC.contextPayload(for: self)
            }
        }
        session.onWorkspaceAction = { [weak owner = serviceOwner, weak session] action, params, completion in
            DispatchQueue.main.async { [weak owner, weak session] in
                guard let self = owner?.conductorHost else {
                    completion(["ok": false, "error": "Pcode.app workspace is no longer available."])
                    return
                }
                guard let session, self.conductorPane?.composer === session else {
                    completion(["ok": false, "error": "Conductor switched profiles; action ignored."])
                    return
                }
                let result = ConductorWorkspaceRPC.handle(
                    action: action,
                    params: params,
                    workspace: self
                )
                completion(result)
            }
        }
        pane.onActivityChange = { [weak owner = serviceOwner] in
            owner?.syncKeepAwake()
        }
        resources.conductorCancellable = Publishers.Merge(
            pane.objectWillChange,
            session.objectWillChange
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak owner = serviceOwner] _ in
            owner?.conductorHost.objectWillChange.send()
        }
        conductorPane = pane
        session.start()
        return pane
    }

    @MainActor
    func toggleConductor() {
        if conductor.isPoppedOut, let controller = conductor.windowController {
            if controller.window?.isKeyWindow == true {
                controller.window?.performClose(nil)
            } else {
                controller.present()
            }
            return
        }
        if conductor.isShowing && spaceLayout.visible.contains(.sessions) {
            dismissConductor()
        } else {
            showConductor(followActiveProject: true)
        }
    }

    @MainActor
    func showConductor(followActiveProject: Bool = false) {
        claimConductor()
        if conductor.isPoppedOut, let controller = conductor.windowController {
            controller.present()
            return
        }
        spaceLayout.activate(.sessions)
        if !conductor.isShowing {
            leaveNavigationLocation()
            conductor.previousResponder = window?.firstResponder
        }
        ProfileStore.shared.reload()
        if followActiveProject {
            let target = Conductor.resolveGlobalOpenTarget(
                currentProfileID: conductorProfileID,
                activeWindowProjectPath: activeWindowProjectPath,
                isConductorRunning: isConductorRunning,
                config: ProfileStore.shared.config
            )
            if target.profileID != conductorProfileID {
                setConductorProfile(target.profileID)
            }
            if target.scopeToAllProjects {
                setConductorScope(.all)
            }
        } else if ProfileStore.shared.profile(id: conductorProfileID) == nil {
            setConductorProfile(Profile.defaultID)
        }
        peek.dismiss(restoreFocus: false)
        // Docked Conductor takes the right edge the `/btw` side card uses (Ctrl+Q reopens it).
        if let composer = selectedPane?.composer, composer.btwDrawer.isOpen {
            composer.closeBtw()
        }
        conductor.isShowing = true
        // Never attach to or race a Conductor host for this profile that is still stopping in the background
        // (e.g. when `setConductorProfile` returned early because `conductorPane` was nil while hidden).
        if resources.conductorPendingStopSessionID == nil,
           conductorPane == nil,
           let nextSaved = Conductor.loadSessionID(forProfile: effectiveConductorProfileID()),
           resources.conductorStoppingSessionIDs.contains(nextSaved)
        {
            resources.conductorProfileSwitchGeneration &+= 1
            let generation = resources.conductorProfileSwitchGeneration
            resources.conductorPendingStopSessionID = nextSaved
            resources.conductorStopWaiters[nextSaved, default: []].append { [weak owner = serviceOwner] in
                guard let self = owner?.resources.conductorPresenter,
                      self.resources.conductorProfileSwitchGeneration == generation else { return }
                self.resources.conductorPendingStopSessionID = nil
                guard self.conductor.isShowing || self.conductor.isPoppedOut else { return }
                let fresh = self.ensureConductorPane(attachExistingHost: false)
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer.focus()
                }
            }
            return
        }
        guard resources.conductorPendingStopSessionID == nil else { return }
        let pane = ensureConductorPane()
        DispatchQueue.main.async { [weak pane] in
            pane?.composer.focus()
        }
    }

    /// Run `body` while suppressing `select(_:)` auto-focus when `condition` is true.
    func withSelectFocusSuppressed<T>(when condition: Bool, _ body: () -> T) -> T {
        guard condition else { return body() }
        let previous = suppressNextSelectFocus
        suppressNextSelectFocus = true
        defer { suppressNextSelectFocus = previous }
        return body()
    }

    /// Only a focused Sessions pane gives its narrow overlay keyboard priority.
    var isConductorSplitOverlay: Bool {
        spaceLayout.focused == .sessions && conductor.isDockedVisible
            && detailSize.width > 0
            && ConductorLayout.shouldUseOverlay(totalWidth: detailSize.width)
    }

    /// True while keyboard focus is inside the docked Conductor card (composer, transcript,
    /// or any header/empty-state control focused via Full Keyboard Access).
    var isConductorFocused: Bool {
        guard spaceLayout.focused == .sessions, conductor.isDockedVisible,
              let pane = conductorPane,
              let responder = window?.firstResponder
        else { return false }
        if pane.ownsFocus(responder) { return true }
        if let view = responder as? NSView,
           let cardView = conductor.cardBoundsView,
           view.window === cardView.window,
           !view.isHiddenOrHasHiddenAncestor,
           selectedPane?.ownsFocus(view) != true
        {
            let cardFrame = cardView.convert(cardView.bounds, to: nil)
            let viewFrame = view.convert(view.bounds, to: nil)
            let center = NSPoint(x: viewFrame.midX, y: viewFrame.midY)
            return cardFrame.contains(center)
        }
        return false
    }

    /// True when pressing Escape in `window` should dismiss docked Conductor.
    ///
    /// In side-by-side split mode, Escape only dismisses Conductor when focus is inside
    /// Conductor (so pressing Escape in the active session on the left never closes it).
    /// In narrow overlay mode, Escape closes Conductor regardless of focus.
    @MainActor
    func canDismissConductorOnEscape(
        in window: NSWindow?,
        isOverlay: Bool,
        requireConductorFocus: Bool = true
    ) -> Bool {
        let hasMarkedText = (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
        let hasAttachedSheetOrChildWindow = window.map {
            $0.attachedSheet != nil || ($0.childWindows?.contains(where: { $0.isVisible }) == true)
        } ?? false
        let hasKeyboardPickerOrOverlay = window.map {
            PCode.keyboardPicker(in: $0) != nil || PCode.keyboardOverlay(in: $0) != nil
        } ?? false
        let hasBlockingWorkspaceOverlay = showingDirectoryPicker
            || showingQuickAddTask
            || editingTask != nil
            || peek.isShowing
            || sessionSearchOwnsEscape
            || hasKeyboardPickerOrOverlay
        let hasActiveConductorPopoverOrMenu = conductorPane?.composer.hasActivePopoverOrMenu == true
        let hasFindBarOrTranscriptSelection: Bool = {
            guard let scroll = conductorPane?.transcriptScrollView else { return false }
            if scroll.isFindBarVisible { return true }
            let doc = scroll.transcriptDocumentView
            return window?.firstResponder === doc && doc.textSelection.selection != nil
        }()
        return ConductorEscapePolicy.shouldDismiss(
            showingConductor: conductor.isShowing,
            isPoppedOut: conductor.isPoppedOut,
            isOverlay: isOverlay,
            requireConductorFocus: requireConductorFocus,
            isConductorFocused: isConductorFocused,
            hasMarkedText: hasMarkedText,
            hasAttachedSheetOrChildWindow: hasAttachedSheetOrChildWindow,
            hasBlockingWorkspaceOverlay: hasBlockingWorkspaceOverlay,
            hasActiveConductorPopoverOrMenu: hasActiveConductorPopoverOrMenu,
            hasFindBarOrTranscriptSelection: hasFindBarOrTranscriptSelection
        )
    }

    @MainActor
    func dismissConductor(recordHistory: Bool = true) {
        guard conductor.isShowing else { return }
        if recordHistory { leaveNavigationLocation() }
        let wasConductorFocused = isConductorFocused
        let conductorResponder = wasConductorFocused ? window?.firstResponder : nil
        conductor.isShowing = false
        let previous = conductor.previousResponder
        conductor.previousResponder = nil
        // If focus is already live outside Conductor (e.g. user pressed ⌥⌘K while working
        // in the active session beside Conductor), keep their current responder intact.
        if !wasConductorFocused,
           let responder = window?.firstResponder as? NSView,
           !responder.isHiddenOrHasHiddenAncestor,
           conductorPane?.ownsFocus(responder) != true
        {
            return
        }
        let showingSessionPane = spaceLayout.focused == .sessions
        if let previous,
           let window,
           let prevView = previous as? NSView,
           prevView.window === window,
           !prevView.isHiddenOrHasHiddenAncestor,
           (!showingSessionPane || selectedPane == nil || selectedPane?.ownsFocus(prevView) == true),
           previous !== window.firstResponder,
           window.makeFirstResponder(previous)
        {
            return
        }
        if showingSessionPane {
            selectedPane?.focusInput()
        }
        // The docked card stays mounted off-screen while hidden, so never leave typing
        // going into its invisible composer.
        if let window, let responder = window.firstResponder,
           responder === conductorResponder || conductorPane?.ownsFocus(responder) == true
        {
            window.makeFirstResponder(nil)
        }
    }

    /// `ConductorBtwPolicy`: whether `pane`'s `/btw` side card may open now.
    @MainActor
    func btwWillOpen(in pane: SessionPane, explicit: Bool) -> Bool {
        let paneVisible = spaceLayout.focused == .sessions && selectedPane === pane
        switch ConductorBtwPolicy.decision(
            conductorDocked: conductor.isDockedVisible,
            paneVisible: paneVisible,
            explicit: explicit
        ) {
        case .open:
            return true
        case .dismissConductorThenOpen:
            dismissConductor()
            return true
        case .skip:
            return false
        }
    }

    @MainActor
    func dismissDockedConductorIfNeeded() {
        if conductor.isDockedVisible {
            dismissConductor(recordHistory: false)
        }
    }

    @MainActor
    func popOutConductor() {
        _ = ensureConductorPane()
        conductor.isShowing = false
        conductor.previousResponder = nil
        conductor.isPoppedOut = true
        if let existing = conductor.windowController {
            existing.present()
            return
        }
        let controller = ConductorWindowController(
            workspace: self,
            ghostty: ghostty
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.conductorWindowDidClose()
            }
        }
        conductor.windowController = controller
        controller.present()
    }

    @MainActor
    func dockConductor() {
        if let controller = conductor.windowController {
            conductor.windowController = nil
            controller.closeProgrammatically()
        }
        conductor.isPoppedOut = false
        showConductor()
    }

    @MainActor
    private func conductorWindowDidClose() {
        conductor.windowController = nil
        conductor.isPoppedOut = false
    }

    @MainActor
    func newConductorConversation(prompt: String? = nil) {
        claimConductor()
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextPrompt = (trimmed?.isEmpty == false) ? trimmed : nil
        let profileID = effectiveConductorProfileID()
        if let existing = conductorPane {
            let composer = existing.composer
            // Check `.failed` before `isBusy` so a failed host with a queued outbox can still recover.
            if case .failed = composer.connection {
                let oldHostID = existing.hostID ?? existing.launchHostID
                let oldSessionID = existing.sessionID
                composer.stop()
                resources.conductorCancellable = nil
                conductorPane = nil
                Conductor.saveSessionID(nil, forProfile: profileID)
                if oldHostID != nil || oldSessionID != nil {
                    DispatchQueue.global(qos: .utility).async {
                        _ = Self.stopHost(hostID: oldHostID, sessionID: oldSessionID)
                    }
                }
                let fresh = ensureConductorPane(attachExistingHost: false)
                if let nextPrompt {
                    _ = fresh.composer.submitPrompt(nextPrompt)
                }
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer.focus()
                }
                return
            }
            if composer.isBusy {
                composer.showToast("Wait for Conductor to finish or press Ctrl+C before starting a new conversation.")
                return
            }
            if nextPrompt != nil, !composer.state.startupError.isEmpty {
                composer.showToast("Fix the startup error before starting a new conversation.")
                return
            }
            if let nextPrompt {
                composer.resetConversationAndSubmit(nextPrompt)
            } else {
                composer.sendSessionCommand("/new")
            }
            composer.focus()
            return
        }
        Conductor.saveSessionID(nil, forProfile: profileID)
        let fresh = ensureConductorPane()
        if let nextPrompt {
            _ = fresh.composer.submitPrompt(nextPrompt)
        }
    }

    @MainActor
    func submitConductorPrompt(_ prompt: String, forProject projectPath: String? = nil) {
        if let projectPath, !projectPath.isEmpty {
            openConductor(forProject: projectPath)
        } else if conductor.isPoppedOut {
            conductor.windowController?.present()
        } else if !conductor.isShowing || !spaceLayout.visible.contains(.sessions) {
            showConductor()
        }
        if let pendingID = resources.conductorPendingStopSessionID {
            let generation = resources.conductorProfileSwitchGeneration
            resources.conductorStopWaiters[pendingID, default: []].append { [weak self] in
                guard let self, self.resources.conductorProfileSwitchGeneration == generation,
                      let pane = self.conductorPane
                else { return }
                _ = pane.composer.submitPrompt(prompt)
                pane.composer.focus()
            }
            return
        }
        let pane = ensureConductorPane()
        _ = pane.composer.submitPrompt(prompt)
        pane.composer.focus()
    }

    /// Ask Conductor to inspect Inbox sessions and report which are actually done vs need attention.
    @MainActor
    func summarizeInbox(projectName: String? = nil, projectPath: String? = nil) {
        submitConductorPrompt(
            Conductor.summarizeInboxPrompt(projectName: projectName),
            forProject: projectPath
        )
    }

    /// Ask Conductor to review pending memory requests, clear stale ones, and summarize the rest.
    @MainActor
    func reviewMemoryRequests(forProfile profileID: UUID? = nil) {
        guard !isConductorRunning else { return }
        if let profileID, profileID != conductorProfileID {
            setConductorProfile(profileID)
        }
        submitConductorPrompt(Conductor.reviewMemoryRequestsPrompt())
    }

    @MainActor
    func markAllSessionsReadFromConductor(projectPath: String? = nil) {
        var params: [String: Any] = ["all": true, "unread": false]
        if let projectPath, !projectPath.isEmpty {
            params["project_path"] = projectPath
        }
        let result = ConductorWorkspaceRPC.handle(
            action: "mark_read",
            params: params,
            workspace: self
        )
        let count = (result["updated_count"] as? Int) ?? 0
        let msg = count == 0
            ? "No unread sessions."
            : "Marked \(count) session\(count == 1 ? "" : "s") read."
        conductorPane?.composer.showToast(msg)
    }

    /// Resolve the model a running Conductor session should switch to when Settings saves
    /// `configured` (empty means "Use Default Session Model", falling back to the profile's
    /// or global default session model).
    static func effectiveConductorModel(
        _ configured: String,
        profileID: UUID = Profile.defaultID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if profileID != Profile.defaultID {
            let profilePrefsURL = ProfileStore.defaultConfigDirURL(env: environment)
                .appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(profileID.uuidString.lowercased(), isDirectory: true)
                .appendingPathComponent("preferences.json")
            if let data = try? Data(contentsOf: profilePrefsURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let raw = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty, !raw.hasPrefix("team:"), raw != AutoPickInfo.spec
            {
                return raw
            }
        }
        let dir = Conductor.directoryPath(profileID: profileID, environment: environment)
        let seed = SessionSeed.load(
            directory: dir,
            projectPath: nil,
            followsAuto: false,
            environment: environment
        )
        let fallback = seed.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fallback.isEmpty, !fallback.hasPrefix("team:"), fallback != AutoPickInfo.spec else {
            return ""
        }
        return fallback
    }

    /// Apply a Conductor model or effort change made in Settings to a live Conductor session.
    /// Passing `model: ""` resolves the effective default session model while keeping the
    /// cleared `conductor_model` preference intact.
    @MainActor
    func applyConductorDefaults(model: String? = nil, effort: String? = nil) {
        guard let composer = resources.conductorPane?.composer else { return }
        Self.applyConductorDefaults(
            to: composer,
            model: model,
            effort: effort,
            profileID: effectiveConductorProfileID()
        )
    }

    @MainActor
    static func applyConductorDefaults(
        to composer: ComposerSession,
        model: String? = nil,
        effort: String? = nil,
        profileID: UUID = Profile.defaultID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        if let model {
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            let effective = effectiveConductorModel(trimmed, profileID: profileID, environment: environment)
            if !effective.isEmpty {
                let previousGlobal = composer.isConductor ? Conductor.loadModel() : nil
                composer.selectModel(effective)
                if trimmed.isEmpty, Conductor.loadModel(environment: environment) != "" {
                    // `ComposerSession.selectModel` persists `conductor_model` for Conductor sessions;
                    // keep the cleared preference so Conductor continues following the default model.
                    Conductor.saveModel("", environment: environment)
                }
                if let previousGlobal, environment != ProcessInfo.processInfo.environment,
                   Conductor.loadModel() != previousGlobal
                {
                    Conductor.saveModel(previousGlobal)
                }
            }
        }
        if let effort, !effort.isEmpty {
            composer.setEffort(effort)
        }
    }

    @MainActor
    func teardownConductor() {
        resources.conductorPresenter?.releaseConductor()
        if let controller = conductor.windowController {
            conductor.windowController = nil
            controller.closeProgrammatically()
        }
        resources.conductorCancellable = nil
        resources.conductorProfileSwitchGeneration &+= 1
        resources.conductorPendingStopSessionID = nil
        resources.conductorStopWaiters.removeAll()
        resources.conductorStoppingSessionIDs.removeAll()
        conductor.isShowing = false
        conductor.isPoppedOut = false
        resources.conductorPane?.composer.stop()
        conductorPane = nil
    }
}
