import AppKit
import Combine
import Darwin
import Foundation
import GhosttyKit
import SwiftUI

private struct TranscriptPausePolicyKey: EnvironmentKey {
    static let defaultValue: TranscriptPausePolicy = .focus
}

/// Whether workspace-level surfaces (an overlay Conductor, Peek, modal overlays) cover the main session.
private struct DetailCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

private struct TranscriptGlancedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The transcripts below stream at a lower frame rate (`TranscriptDocumentView.isGlanced`).
    var pcodeTranscriptGlanced: Bool {
        get { self[TranscriptGlancedKey.self] }
        set { self[TranscriptGlancedKey.self] = newValue }
    }

    /// How live transcripts below decide they are paused (`TranscriptPausePolicy`).
    var pcodeTranscriptPausePolicy: TranscriptPausePolicy {
        get { self[TranscriptPausePolicyKey.self] }
        set { self[TranscriptPausePolicyKey.self] = newValue }
    }

    /// Set by the workspace on its main session; `InspectorSplit` folds it into the policy.
    var pcodeDetailCovered: Bool {
        get { self[DetailCoveredKey.self] }
        set { self[DetailCoveredKey.self] = newValue }
    }
}

enum TranscriptEventTarget {
    // Registry IDs can restart with the host. Prefer the list to an unrelated call.
    static func command(_ id: String, in commands: [InspectorCommandItem]) -> String? {
        guard !id.isEmpty else { return nil }
        let matches = commands.filter {
            $0.parentCallID.isEmpty && ($0.jobID == id || $0.id == "job:\(id)" || $0.id == id)
        }
        return matches.count == 1 ? matches.first?.id : nil
    }

    static func worker(_ id: String, in agents: [InspectorAgentItem]) -> InspectorAgentItem? {
        guard !id.isEmpty else { return nil }
        let matches = agents.filter { $0.workerID == id || $0.id == id }
        return matches.count == 1 ? matches.first : nil
    }

    // Scheduled sends carry the prompt, not the schedule ID. Never open another
    // schedule's editor if the original has been edited or deleted.
    static func schedule(_ prompt: String, sessionID: String?, in schedules: [Schedule]) -> Schedule? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        let matches = schedules.filter {
            $0.prompt == prompt && ($0.sessionID == sessionID || $0.lastSessionID == sessionID || $0.runs.contains(sessionID))
        }
        return matches.count == 1 ? matches.first : nil
    }
}

/// Opening a side thread marks it read. When a summary has no thread ID, let
/// the reader choose rather than opening an unrelated unread conversation.
private final class SideThreadMenu: NSMenu {
    weak var composer: ComposerSession?

    func show(for session: ComposerSession) {
        let threads = ComposerSession.threads(session.asideList)
        guard threads.count > 1 else {
            session.openBtw(thread: threads.first)
            return
        }
        composer = session
        for thread in threads.reversed() {
            addItem(withTitle: thread, action: #selector(openThread(_:)), keyEquivalent: "").target = self
        }
        popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func openThread(_ item: NSMenuItem) {
        composer?.openBtw(thread: item.title)
    }
}

/// SwiftUI `NSViewRepresentable` hosting `TranscriptScrollView` connected to
/// `LiveTranscriptController`.
struct LiveTranscriptRepresentable: FillingRepresentable {
    let sessionID: String?
    var hostID: String? = nil
    let theme: TranscriptTheme
    let typography: Typography
    let controller: LiveTranscriptController
    var bottomContentInset: CGFloat = 0
    var topContentInset: CGFloat = 0
    var extraBottomScrollPadding: CGFloat = 0
    /// The session pane this transcript belongs to.
    weak var nativePane: SessionPane?
    /// Draw the session's result below the last row (`TranscriptResultFooter`).
    var showsResultFooter = false

    /// The session's own pane ends its transcript in the result; anywhere else (Peek,
    /// Conductor) the transcript ends at its last row.
    private func syncResultFooter(_ document: TranscriptDocumentView) {
        guard showsResultFooter, let pane = nativePane,
              let workspace = WorkspaceController.existing?.workspace.presentation(for: pane)
        else {
            document.removeResultFooter()
            document.doneSync.disconnect()
            return
        }
        document.doneSync.connect(pane: pane, workspace: workspace)
        pane.questions.connect(document, pane: pane, store: workspace.resources.attention)
        TranscriptResultFooter.install(in: document, pane: pane, workspace: workspace, theme: theme)
    }

    /// The pane this transcript belongs to, held weakly.
    private func paneResolver() -> () -> SessionPane? {
        weak var native = nativePane
        return { native }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TranscriptScrollView {
        // A native pane shown again picks up its parked transcript, rows and scroll intact;
        // `updateNSView` brings its appearance up to date if that changed meanwhile.
        // A Peek of the pane hosts this same representable, configured the same way here and in
        // `updateNSView`, so a view parked from Peek is as good as one parked from the pane.
        let parked = nativePane.flatMap {
            ParkedTranscripts.shared.take(for: $0, sessionID: sessionID, hostID: hostID)
        }
        let scrollView = parked?.scrollView ?? TranscriptScrollView(typography: typography, theme: theme)
        scrollView.bottomContentInset = bottomContentInset
        scrollView.topContentInset = topContentInset
        scrollView.extraBottomScrollPadding = extraBottomScrollPadding
        scrollView.transcriptDocumentView.following.holdsAtAnswers = true
        syncResultFooter(scrollView.transcriptDocumentView)
        scrollView.followComposerToast(nativePane?.composer.$toast.eraseToAnyPublisher())
        // So a live peek of this pane scrolls this transcript, not another pane's.
        nativePane?.transcriptScrollView = scrollView
        if showsResultFooter { nativePane?.questions.refresh(returning: true) }
        scrollView.followTurn(in: nativePane)
        // Opened with a response unread: note where the new part starts once history lands.
        let openingPane = paneResolver()()
        let boundary = openingPane?.unreadBoundary
        let completedUnread = openingPane?.unseen == true && openingPane?.activity == .idle
        // Opened for its result (a review): the end of the transcript, not the unread boundary.
        let landsAtResult = openingPane?.takeLandsAtResultOnMount() ?? false
        if landsAtResult {
            DispatchQueue.main.async { [weak doc = scrollView.transcriptDocumentView] in
                doc?.scrollToBottomAndPin(byReader: true)
            }
        }
        if boundary != nil || completedUnread || parked != nil {
            // A parked view may still hold a boundary from before the pane was read: nil clears it.
            scrollView.transcriptDocumentView.showUnread(
                after: boundary, scroll: !landsAtResult && (boundary != nil || completedUnread),
                preferAnswer: completedUnread, previous: openingPane?.previousReadingPosition)
        }
        scrollView.isContentVisible = context.environment.pcodeWindowOnScreen
        scrollView.pausePolicy = context.environment.pcodeTranscriptPausePolicy
        scrollView.transcriptDocumentView.isGlanced = context.environment.pcodeTranscriptGlanced
        wireFocusHandlers(on: scrollView)
        wireWorkspaceRecovery()
        if let parked {
            context.coordinator.lastTheme = parked.theme
            context.coordinator.lastTypographySnapshot = parked.typography
            context.coordinator.lastTypographyObjectID = parked.typographyID
        } else {
            context.coordinator.lastTheme = theme
            context.coordinator.lastTypographySnapshot = typography.snapshot
            context.coordinator.lastTypographyObjectID = ObjectIdentifier(typography)
        }
        context.coordinator.lastRequestedSessionID = sessionID
        context.coordinator.lastRequestedHostID = hostID
        context.coordinator.controller = controller
        context.coordinator.nativePane = nativePane
        let sid = sessionID
        let hid = hostID
        // Rows added while it was off screen are already here. Go to the live tail, or to the
        // answer if the turn ended meanwhile, as a fresh view would, unless the reader had scrolled away or there is something unread to show.
        let followsTail = parked?.isWarm == true && !landsAtResult && boundary == nil && !completedUnread
        DispatchQueue.main.async { [weak controller, weak doc = scrollView.transcriptDocumentView, weak pane = paneResolver()()] in
            guard let controller, let doc else { return }
            controller.attach(sessionID: sid, hostID: hid, documentView: doc)
            if followsTail, controller.drewWhileWarm { doc.openPeek(running: controller.sessionState.busy) }
            pane?.retryPendingPosition()
        }
        return scrollView
    }

    func updateNSView(_ nsView: TranscriptScrollView, context: Context) {
        let coord = context.coordinator
        let snap = typography.snapshot
        let typoID = ObjectIdentifier(typography)

        nsView.bottomContentInset = bottomContentInset
        nsView.topContentInset = topContentInset
        nsView.extraBottomScrollPadding = extraBottomScrollPadding
        nsView.isContentVisible = context.environment.pcodeWindowOnScreen
        nsView.pausePolicy = context.environment.pcodeTranscriptPausePolicy
        nsView.transcriptDocumentView.isGlanced = context.environment.pcodeTranscriptGlanced
        wireFocusHandlers(on: nsView)
        wireWorkspaceRecovery()
        syncResultFooter(nsView.transcriptDocumentView)

        if coord.lastTypographyObjectID != typoID {
            coord.lastTypographyObjectID = typoID
            nsView.subscribeTypography(typography)
        }
        if coord.lastTheme != theme || coord.lastTypographySnapshot != snap {
            coord.lastTheme = theme
            coord.lastTypographySnapshot = snap
            nsView.transcriptDocumentView.updateAppearance(typography: snap, theme: theme)
            nsView.applyTheme(theme)
        }
        let sid = sessionID
        let hid = hostID
        if coord.lastRequestedSessionID != sid || coord.lastRequestedHostID != hid {
            coord.lastRequestedSessionID = sid
            coord.lastRequestedHostID = hid
            DispatchQueue.main.async { [weak controller, weak doc = nsView.transcriptDocumentView] in
                guard let controller, let doc else { return }
                controller.attach(sessionID: sid, hostID: hid, documentView: doc)
            }
        }
    }

    private func wireWorkspaceRecovery() {
        let paneFor = paneResolver()
        controller.maxRelaunchAttempts = Workspace.maxHostRelaunchAttempts
        if let session = nativePane?.composer {
            // The composer spawned this host and owns relaunching it.
            controller.onRequestRelaunch = { [weak session] isManual, _ in
                session?.requestRelaunch(isManual: isManual) ?? .keepWaiting
            }
            controller.liveThinkingMode = { [weak session] in
                session?.state.thinkingMode
            }
        } else {
            controller.onRequestRelaunch = { _, _ in .failed("The session host didn't start in time.") }
            controller.liveThinkingMode = nil
        }
        paneFor()?.startDebugActivityFeed()
        controller.deferInspectorPreload = {
            MainActor.assumeIsolated {
                guard let pane = paneFor() else { return false }
                return pane.agentsStore.overview.mode != .hidden
            }
        }
        controller.coalescingHostEvents = { body in
            // Catch-up is applied on the main queue (`connectToHost`).
            MainActor.assumeIsolated {
                if let pane = paneFor() {
                    pane.coalescingInspectorRebuilds(body)
                } else {
                    body()
                }
            }
        }
        controller.onHostEvent = { event in
            let forward: @MainActor () -> Void = {
                guard let pane = paneFor() else { return }
                pane.applyInspectorEvent(event)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(forward)
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated(forward)
                }
            }
        }
    }

    private func wireFocusHandlers(on scrollView: TranscriptScrollView) {
        let paneFor = paneResolver()
        /// The view that takes typing: the composer's text view.
        let input: () -> NSView? = { paneFor()?.composer.textView }
        scrollView.transcriptDocumentView.onReturnFocusToComposer = {
            paneFor()?.focusInput()
        }
        scrollView.transcriptDocumentView.onAskAbout = nativePane == nil ? nil : { quote in
            guard let pane = paneFor() else { return }
            pane.composer.addQuote(quote)
        }
        scrollView.transcriptDocumentView.onReferenceLines = nativePane == nil ? nil : { lines, snippet in
            guard let pane = paneFor() else { return }
            // An edit has the path its tool was given; the side panel's diffs are relative.
            let path = PathNormalizer.normalize(
                rawPath: lines.path, sessionDirectory: pane.changesStore.sessionDirectory ?? pane.directory
            ).displayPath
            pane.revealComposer()
            pane.composer.addLines(LineReference(path: path, lines: lines.lines), snippet: snippet)
        }
        scrollView.transcriptDocumentView.onShowPage = nativePane == nil ? nil : { file in
            paneFor()?.openFileInInspector(path: file.path, asPage: true)
        }
        // A file or image dropped on the scrollback goes to this pane's composer.
        scrollView.onDropFiles = nativePane == nil ? nil : { board in
            paneFor()?.composer.pasteImage(from: board) ?? false
        }
        scrollView.transcriptDocumentView.onUserScrolledToEnd = {
            guard let pane = paneFor() else { return }
            pane.commandWorkspace?.userReachedTranscriptEnd(pane)
        }
        scrollView.transcriptDocumentView.onWillJump = {
            guard let pane = paneFor(), pane.commandWorkspace?.selectedPane === pane else { return }
            pane.commandWorkspace?.leaveNavigationLocation()
        }
        scrollView.transcriptDocumentView.onInspectDiff = { callID, path in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.changesStore.setDefersHunkParsing(false)
                pane.flushDeferredInspectorEvents()
                let displayPath: String
                let scope: DiffScope
                if !callID.isEmpty, let single = pane.changesStore.singleEdit(for: callID) {
                    displayPath = single.path
                    scope = .singleEdit(callID: callID)
                } else {
                    displayPath = PathNormalizer.normalize(
                        rawPath: path,
                        sessionDirectory: pane.changesStore.sessionDirectory
                    ).displayPath
                    scope = .session
                }
                pane.filesStore.willNavigate?(.diff(displayPath, scope: scope))
                if let workspace = pane.commandWorkspace,
                   workspace.selectedPane === pane
                {
                    workspace.dismissDockedConductorIfNeeded()
                }
                pane.inspectorState.openChanges(filePath: displayPath, scope: scope)
            }
        }
        scrollView.transcriptDocumentView.onInspectFile = { path, startLine, endLine in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.openFileInInspector(path: path, line: startLine, endLine: endLine)
            }
        }
        scrollView.transcriptDocumentView.pathLinkBaseDirectoriesProvider = {
            guard let pane = paneFor() else { return [] }
            return MainActor.assumeIsolated { [pane.filesStore.sessionDirectory] }
        }
        scrollView.transcriptDocumentView.onOpenCommit = { hash in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.changesStore.setDefersHunkParsing(false)
                pane.filesStore.willNavigate?(.commit(hash))
                if let workspace = pane.commandWorkspace, workspace.selectedPane === pane {
                    workspace.dismissDockedConductorIfNeeded()
                }
                pane.inspectorState.openCommit(hash)
            }
        }
        scrollView.transcriptDocumentView.linkPeekSources = LinkPeekSources(
            sessionDiff: { path in
                guard let store = paneFor()?.changesStore else { return nil }
                return store.files(for: .session).first { $0.absolutePath == path }
            },
            project: { paneFor().flatMap { $0.commandWorkspace?.projectPath(for: $0) } })
        scrollView.transcriptDocumentView.jobTail = { jobID in
            guard let pane = paneFor() else { return nil }
            return await HostControlRPC.jobTail(jobID, sessionID: pane.sessionID, hostID: pane.controlHostID)
        }
        // Backlog task IDs in prose (`Backlog task filed (3552b884)`) open the task's detail sheet.
        func boardTask(_ id: String) -> (projectPath: String, task: BoardTask)? {
            guard let pane = paneFor() else { return nil }
            return MainActor.assumeIsolated {
                guard let workspace = pane.commandWorkspace else { return nil }
                let projectPath = workspace.projectPath(for: pane)
                return workspace.resources.taskBoard.tasks(for: projectPath).first(where: { $0.id == id }).map { (projectPath, $0) }
            }
        }
        scrollView.transcriptDocumentView.taskLinkExists = { id in boardTask(id) != nil }
        scrollView.transcriptDocumentView.onOpenTask = { id in
            guard let pane = paneFor(), let found = boardTask(id) else { return }
            MainActor.assumeIsolated {
                pane.commandWorkspace?.editingTask =
                    TaskEditTarget(projectPath: found.projectPath, task: found.task)
            }
        }
        @MainActor func prepareActivity(_ pane: SessionPane) {
            if let workspace = pane.commandWorkspace, workspace.selectedPane === pane {
                workspace.dismissDockedConductorIfNeeded()
            }
            pane.flushDeferredInspectorEvents()
        }
        scrollView.transcriptDocumentView.onOpenEvent = { source, id, messageID in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                let state = pane.inspectorState
                switch source {
                case "job":
                    prepareActivity(pane)
                    let call = TranscriptEventTarget.command(id, in: pane.commandsStore.commands)
                    if call == nil {
                        state.focusedCommandID = nil
                        state.focusedAgentID = nil
                        state.activityFilter = .commands
                        state.activityToolFilter = .kind(.shell)
                    }
                    state.openCommand(callID: call)
                case "worker", "worker_message", "worker_question":
                    if pane.showAgentThread(worker: id, in: pane.commandWorkspace, messageID: messageID) { return }
                    prepareActivity(pane)
                    let agent = TranscriptEventTarget.worker(id, in: pane.agentsStore.agents)
                    if agent == nil { state.activityFilter = .agents }
                    state.openAgent(callID: agent?.id, focusAnswer: source == "worker_question")
                case "handback":
                    state.selectTab(.gui)
                case "schedule":
                    guard let workspace = pane.commandWorkspace else { return }
                    let path = workspace.projectPath(for: pane)
                    guard let schedule = TranscriptEventTarget.schedule(
                        id, sessionID: pane.sessionID, in: workspace.resources.taskBoard.schedules(for: path)
                    ) else {
                        pane.composer.showToast("Couldn't identify this schedule. Check Scheduled in the sidebar.")
                        return
                    }
                    workspace.presentSchedule(schedule, projectPath: path)
                case "conductor":
                    guard let workspace = pane.commandWorkspace else { return }
                    if id.isEmpty { workspace.showConductor() }
                    else { SystemURLHandler.shared.show(.session(id), workspace) }
                case "side":
                    let composer = pane.composer
                    if id.isEmpty {
                        SideThreadMenu(title: "Side chats").show(for: composer)
                    } else {
                        composer.openBtw(thread: id)
                    }
                default:
                    break
                }
            }
        }
        scrollView.transcriptDocumentView.onInspectAgent = { callID in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.showAgentOverview(in: pane.commandWorkspace, callID: callID)
            }
        }
        scrollView.transcriptDocumentView.onToggleAgentCard = nativePane == nil ? nil : { callID in
            guard let pane = paneFor() else { return false }
            return MainActor.assumeIsolated { pane.toggleAgentCard(callID, in: pane.commandWorkspace) }
        }
        scrollView.transcriptDocumentView.followOpenAgentCards(of: nativePane?.agentsStore.overview)
        scrollView.transcriptDocumentView.onInspectCommand = { callID, command in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                prepareActivity(pane)
                if pane.commandsStore.command(for: callID) != nil {
                    pane.inspectorState.openCommand(callID: callID)
                } else if !command.isEmpty,
                          let matched = pane.commandsStore.commands.first(where: { $0.command == command }) {
                    pane.inspectorState.openCommand(callID: matched.id)
                } else {
                    pane.inspectorState.openCommand(callID: callID)
                }
            }
        }
        scrollView.transcriptDocumentView.onVisibleTurnChanged = { [weak scrollView] turnID in
            guard let pane = paneFor() else { return }
            // Catch-up layout can run inside updateNSView. Publish after SwiftUI's
            // update, and only for the latest turn of the still-mounted transcript.
            DispatchQueue.main.async { [weak pane, weak scrollView] in
                guard let pane, let scrollView, pane.shownTranscript === scrollView,
                      scrollView.transcriptDocumentView.places.shownTurnID == turnID,
                      pane.treeStore.visibleTurnID != turnID else { return }
                pane.treeStore.visibleTurnID = turnID
            }
        }
        // From a live Peek: switch to the session first, so the restored context
        // (or a prompt put back for editing) lands where you're looking.
        let selectFromPeek: @MainActor (SessionPane) -> Void = { pane in
            if let workspace = pane.commandWorkspace,
               workspace.selected != pane.id,
               workspace.panes.contains(where: { $0 === pane }) {
                workspace.select(pane)
            }
        }
        let navigateFromTranscript: (_ nodeID: String, _ focusComposer: Bool) -> Void = { nodeID, focusComposer in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                guard !pane.treeStore.isNavigatingTree, !pane.treeStore.isBusy else { return }
                selectFromPeek(pane)
                pane.treeStore.isNavigatingTree = true
                HostControlRPC.navigateTree(
                    nodeID: nodeID,
                    sessionID: pane.sessionID,
                    hostID: pane.controlHostID
                ) { [weak pane] result in
                    guard let pane else { return }
                    pane.treeStore.isNavigatingTree = false
                    switch result {
                    case .success:
                        if focusComposer { pane.refocusAfterTreeNavigation() }
                    case .failure(let error):
                        pane.composer.showToast(error.localizedDescription)
                    }
                }
            }
        }
        scrollView.transcriptDocumentView.menus.onEditTurn = { turnID, prompt in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                selectFromPeek(pane)
                pane.editPrompt(turnID: turnID, shown: prompt)
            }
        }
        scrollView.transcriptDocumentView.menus.onEditWaitingPrompt = { prompt in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                selectFromPeek(pane)
                pane.editWaitingPrompt(prompt, startsTurn: true)
            }
        }
        scrollView.transcriptDocumentView.menus.onBranchFromTurn = { turnID in
            navigateFromTranscript(turnID, true)
        }
        scrollView.transcriptDocumentView.menus.onSwitchBranchTarget = { targetID in
            navigateFromTranscript(targetID, false)
        }
        scrollView.transcriptDocumentView.menus.onForkSessionFromTurn = { turnID, turnNumber, promptExcerpt in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                guard let workspace = pane.commandWorkspace,
                      let target = workspace.forkTarget(
                          for: pane,
                          turnID: turnID,
                          turnNumber: turnNumber,
                          turnPromptExcerpt: promptExcerpt.isEmpty ? nil : promptExcerpt)
                else { return }
                workspace.presentForkSheet(target)
            }
        }
        scrollView.transcriptDocumentView.menus.onShowTurnInTree = { [weak scrollView] turnID in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                let workspace = pane.commandWorkspace
                ConversationTreePopup.present(
                    for: pane,
                    in: scrollView?.window ?? workspace?.window,
                    ghostty: workspace?.ghostty,
                    initialSelectedNodeID: turnID)
            }
        }
        if let pane = paneFor() {
            weak var docView = scrollView.transcriptDocumentView
            pane.navigationPosition = { docView?.navigationPosition() }
            pane.onRestoreNavigationPosition = { position in
                guard let docView else { return false }
                switch position {
                case .bottom:
                    docView.scrollToBottomAndPin()
                    return true
                case .turn(let id, let offset):
                    return docView.scrollToTurn(id, offset: offset)
                case .match(let match):
                    return docView.revealSearchMatch(match)
                }
            }
            pane.onScrollToTurn = { turnID in
                docView?.scrollToTurn(turnID) ?? false
            }
            pane.onRevealTranscriptItem = { callID in
                docView?.revealItem(callID: callID) ?? false
            }
            MainActor.assumeIsolated {
                pane.treeStore.onActivePromptTurnIDsChanged = nil
                pane.treeStore.onTreeSnapshotChanged = { snapshot in
                    docView?.applyTreeSnapshot(snapshot)
                }
                if let sid = sessionID, !sid.isEmpty {
                    pane.treeStore.setSessionID(sid)
                }
                let snapshot = pane.treeStore.currentTranscriptSnapshot()
                if docView?.menus.treeSnapshot != snapshot {
                    docView?.applyTreeSnapshot(snapshot)
                }
                docView?.setEditingTurn(pane.composer.promptEdit?.turnID)
            }
        }
        scrollView.composerHasSelection = {
            guard let text = paneFor()?.composer.textView else { return false }
            return text.selectedRange().length > 0
        }
        scrollView.onFindBarChange = { [weak controller] shown in controller?.findBarShown = shown }
        // A new or parked view may come back with its bar the other way; not during a view update.
        let finding = scrollView.isFindBarVisible
        if controller.findBarShown != finding {
            DispatchQueue.main.async { [weak controller] in controller?.findBarShown = finding }
        }
        scrollView.canHandleFindShortcut = { [weak scrollView] in
            guard let scrollView,
                  !scrollView.isHiddenOrHasHiddenAncestor,
                  let window = scrollView.window,
                  window.isKeyWindow,
                  let responder = window.firstResponder as? NSView
            else { return false }
            if responder === scrollView || responder.isDescendant(of: scrollView) {
                return true
            }
            if let view = input(), responder === view || responder.isDescendant(of: view) {
                return true
            }
            return false
        }
        scrollView.paneActivityProvider = { [weak scrollView] in
            scrollView?.evaluatePaneActivity(input: input())
                ?? PaneActivity(isActive: false, isOnScreen: false, isCovered: false)
        }
        scrollView.refreshPaneActiveState()
    }

    static func dismantleNSView(_ nsView: TranscriptScrollView, coordinator: Coordinator) {
        let controller = coordinator.controller
        weak var document = nsView.transcriptDocumentView
        weak var pane = coordinator.nativePane
        // Held until the block below decides whether to park it.
        let view: TranscriptScrollView? = coordinator.nativePane != nil ? nsView : nil
        let theme = coordinator.lastTheme
        let typography = coordinator.lastTypographySnapshot
        let typographyID = coordinator.lastTypographyObjectID
        nsView.isContentVisible = false
        if let pane, pane.transcriptScrollView === nsView { pane.transcriptScrollView = nil }
        DispatchQueue.main.async {
            // A native pane's controller outlives its views: a new view (the pane shown
            // again, a live peek) may have attached it already, and must keep it.
            guard let controller, controller.isAttached(to: document) else { return }
            if let pane, pane.transcriptScrollView === view { pane.transcriptScrollView = nil }
            // Still open: keep the transcript for when the pane is shown again.
            if let pane, let view, view.superview == nil,
               WorkspaceController.existing?.workspace.panes.contains(where: { $0 === pane }) == true
            {
                ParkedTranscripts.shared.park(.init(
                    pane: pane, controller: controller, scrollView: view,
                    theme: theme, typography: typography, typographyID: typographyID))
            }
            if !controller.isParked && !controller.isWarm { controller.detach() }
        }
    }

    final class Coordinator {
        var lastTheme: TranscriptTheme?
        var lastTypographySnapshot: TypographySnapshot?
        var lastTypographyObjectID: ObjectIdentifier?
        var lastRequestedSessionID: String?
        var lastRequestedHostID: String?
        weak var controller: LiveTranscriptController?
        weak var nativePane: SessionPane?
    }
}

/// A session pane's live AppKit transcript, above its composer.
struct MainWindowTranscriptView: View {
    @Environment(\.pcodePalette) private var pcodePalette
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let sessionID: String?
    var hostID: String? = nil
    let bottomContentInset: CGFloat
    /// What the plan drawer covers at the top of the transcript.
    var topContentInset: CGFloat = 0
    /// The session pane: its composer owns the controller (to show prompts sent
    /// before the host attached).
    let nativePane: SessionPane
    /// Optional background override (e.g. Conductor's lifted side-card surface) so the
    /// transcript scroll view and dissolve gradients stay seamless with their card chrome.
    var surfaceBackground: NSColor? = nil
    /// Draw the session's result below the last row.
    var showsResultFooter = false
    @ObservedObject private var typography = Typography.shared
    @StateObject private var controller: LiveTranscriptController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        sessionID: String?,
        hostID: String? = nil,
        bottomContentInset: CGFloat,
        topContentInset: CGFloat = 0,
        nativePane: SessionPane,
        surfaceBackground: NSColor? = nil,
        showsResultFooter: Bool = false
    ) {
        self.sessionID = sessionID
        self.hostID = hostID
        self.bottomContentInset = bottomContentInset
        self.topContentInset = topContentInset
        self.nativePane = nativePane
        self.surfaceBackground = surfaceBackground
        self.showsResultFooter = showsResultFooter
        _controller = StateObject(wrappedValue: nativePane.composer.transcript)
    }
    @State private var pendingOverlayHeight: CGFloat = 0
    /// Fade above the opaque inset band; below the Jump-to-bottom button's 14pt offset.
    static let insetFadeHeight: CGFloat = 12

    /// The pane says nothing while its host starts, restarts or reconnects: sent
    /// messages wait in the composer, whose strip is the one sign of it. Only a failure,
    /// which needs the user, shows.
    private var showsConnectionCard: Bool {
        let state = controller.connectionState
        if state == .connected { return false }
        // The composer renders its own host-failure notice (with Reopen + Dismiss)
        // when `composer.connection` is `.failed`; avoid stacking a second error card.
        if case .failed = nativePane.composer.connection { return false }
        return state.showsAction
    }

    private var pendingScrollPadding: CGFloat {
        controller.visiblePendingPrompts.isEmpty
            ? 0
            : (pendingOverlayHeight > 0 ? pendingOverlayHeight + 10 : 0)
    }

    /// Extra scrollback clearance beyond the dock's band: pending prompts, plus the fade
    /// above the band so the last line rests fully clear of it at the bottom.
    private var extraScrollPadding: CGFloat {
        pendingScrollPadding + (bottomContentInset > 0 ? Self.insetFadeHeight : 0)
    }

    private var baseBackgroundNSColor: NSColor {
        surfaceBackground ?? NSColor(surfaceColors.background)
    }

    private var baseBackgroundColor: Color {
        Color(nsColor: baseBackgroundNSColor)
    }

    private var transcriptTheme: TranscriptTheme {
        TranscriptTheme.make(
            background: baseBackgroundNSColor,
            foreground: NSColor(surfaceColors.foreground),
            palette: pcodePalette)
    }

    private var colorScheme: ColorScheme {
        baseBackgroundNSColor.isLightColor ? .light : .dark
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            LiveTranscriptRepresentable(
                sessionID: sessionID,
                hostID: hostID,
                theme: transcriptTheme,
                typography: typography,
                controller: controller,
                bottomContentInset: bottomContentInset,
                topContentInset: topContentInset,
                extraBottomScrollPadding: extraScrollPadding,
                nativePane: nativePane,
                showsResultFooter: showsResultFooter)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if bottomContentInset > 0 {
                // The whole composer inset band (0..<bottomContentInset) is opaque, so the
                // dock's status strip at its top sits on a solid surface with no text behind it;
                // scrolling lines melt out in a short fade just above the band. The fade stays
                // under the 14pt gap below the Jump-to-bottom button so it never veils it.
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [
                            baseBackgroundColor.opacity(0),
                            baseBackgroundColor,
                        ],
                        startPoint: .top,
                        endPoint: .bottom)
                        .frame(height: Self.insetFadeHeight)
                    baseBackgroundColor
                        .frame(height: bottomContentInset)
                }
                .allowsHitTesting(false)
            }

            VStack(spacing: 8) {
                if !controller.visiblePendingPrompts.isEmpty {
                    PendingPromptsOverlay(
                        prompts: controller.visiblePendingPrompts,
                        theme: transcriptTheme,
                        typography: typography,
                        onEdit: { nativePane.editWaitingPrompt($0.text, startsTurn: false) })
                        .background(
                            GeometryReader { proxy in
                                Color.clear
                                    .onAppear { pendingOverlayHeight = proxy.size.height }
                                    .onChange(of: proxy.size.height) { _, newHeight in
                                        pendingOverlayHeight = newHeight
                                    }
                            }
                            .allowsHitTesting(false)
                        )
                }

                if showsConnectionCard {
                    HostConnectionCard(
                        state: controller.connectionState,
                        onReopen: { controller.reopenHost() })
                        .padding(.horizontal, 18)
                        .allowsHitTesting(controller.connectionState.showsAction)
                        .transition(.opacity)
                }
            }
            .padding(.bottom, max(12, bottomContentInset + 10))
        }
        .animation(
            Motion.overlay(isOpen: showsConnectionCard, reduceMotion: reduceMotion),
            value: controller.connectionState)
        .animation(Motion.promptQueue(reduceMotion: reduceMotion), value: controller.visiblePendingPrompts)
        .onChange(of: controller.visiblePendingPrompts.isEmpty) { _, isEmpty in
            if isEmpty { pendingOverlayHeight = 0 }
        }
        .background(baseBackgroundColor)
        .environment(\.colorScheme, colorScheme)
    }
}
