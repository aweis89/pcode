import AppKit
import Foundation
import SwiftUI

extension Workspace {
    /// Host replies can arrive after another window became key. Conductor lives
    /// outside the shared pane list and has its own presenter.
    func commandPane(for session: ComposerSession) -> SessionPane? {
        if let pane = resources.conductorPane, pane.composer === session { return pane }
        return panes.first { $0.composer === session }
    }

    func commandPresentation(for pane: SessionPane) -> Workspace? {
        if resources.conductorPane === pane { return resources.conductorPresenter }
        guard panes.contains(where: { $0 === pane }) else { return nil }
        // presentation(for:) falls back to its receiver for parked panes. Only
        // offer a fallback that won't have to switch Spaces to show the project.
        let path = projectPath(for: pane)
        if includesProject(path) { return presentation(for: pane) }
        return presentations.first { $0.includesProject(path) }?.presentation(for: pane)
    }
}

extension SessionPane {
    var commandWorkspace: Workspace? {
        WorkspaceController.existing?.workspace.commandPresentation(for: self)
    }
}

/// The `Context` for a real pane: its composer session, the host connection, and
/// the workspace window it lives in. `HostRequests` builds one per command.
extension NativeCommands.Context {
    static func live(session: ComposerSession, client: HostRPCClient?) -> Self {
        let pane = WorkspaceController.existing?.workspace.commandPane(for: session)
        let present: (NativeCommands.Presentation) -> Void = { presentation in
            // The model picker drops down from the composer's model pill
            // whenever the pane is showing that pill.
            if case .modelPicker(let picker) = presentation, session.modelPillAnchors > 0 {
                let previous = picker.onClosed
                picker.onClosed = { [weak session, weak picker] in
                    previous?()
                    guard let session, session.modelPopover === picker else { return }
                    session.modelPopover = nil
                    if session.popoverRefocuses {
                        DispatchQueue.main.async {
                            if session.textView?.window?.isKeyWindow == true { session.focus() }
                        }
                    }
                }
                session.modelPopover = picker
                return
            }
            let workspace = pane?.commandWorkspace
            NativeSheetPresenter.present(
                presentation, in: session.textView?.window ?? workspace?.window, ghostty: workspace?.ghostty)
        }
        let toast: (String) -> Void = { session.showToast($0) }
        return Self(
            workspace: session.directory,
            hostID: session.hostID,
            state: { session.state },
            catalog: {
                let excluded = session.isConductor ? CommandCatalog.conductorExcludedCommands : []
                return CommandCatalog(
                    snapshot: CommandCatalog.Snapshot(sessionState: session.sessionState) ?? .init(),
                    excludedCommands: excluded)
            },
            transcript: { [weak pane] in
                NativeCommands.messages(pane?.transcriptScrollView?.transcriptDocumentView.items ?? [])
            },
            // The session's own: asked before the host is up, it waits for it.
            request: { method, args, completion in session.request(method, args, completion: completion) },
            notify: { method, args in client?.notify(method, args) },
            toast: toast,
            present: present,
            perform: { action in
                NativeCommands.perform(
                    action, session: session, pane: pane, workspace: pane?.commandWorkspace, present: present, toast: toast)
            },
            showThinking: { [weak pane] in
                MainActor.assumeIsolated {
                    pane?.transcriptScrollView?.transcriptDocumentView.showThinking
                }
            },
            thinkingBeforeShown: { [weak pane] in
                MainActor.assumeIsolated {
                    pane?.transcriptScrollView?.transcriptDocumentView.thinkingBeforeShown
                }
            })
    }
}

extension NativeCommands {
    /// The conversation's prompts and finished answers, from the native transcript's rows.
    static func messages(_ items: [TranscriptItem]) -> [Message] {
        var messages: [Message] = []
        /// An answer, after the write-up it only signs off (`Narration.fullerReply`).
        func addAnswer(_ markdown: String, at index: Int) {
            if let key = Narration.messageID(for: items[index]) {
                let start = Narration.messageStart(key, endingAt: index, in: items)
                if let fuller = Narration.fullerReply(before: start, in: items) {
                    let rows = items[fuller.index...].prefix { Narration.messageID(for: $0) == fuller.messageID }
                    let text = Narration.fullMarkdown(of: rows)
                    // An earlier turn's own answer is listed already.
                    if !messages.contains(where: { $0.role == .assistant && $0.text == text }) {
                        messages.append(Message(role: .assistant, text: text))
                    }
                }
            }
            messages.append(Message(role: .assistant, text: markdown))
        }
        for (index, item) in items.enumerated() {
            switch item.payload {
            case .prompt(_, let text, let isSide) where !isSide:
                messages.append(Message(role: .user, text: text))
            case .answerActions(let markdown):
                addAnswer(markdown, at: index)
            // An answer ending in prose carries its copy text on that row instead
            // (`finishStreamingTurn`), which is how most answers end.
            case .prose(_, _, let copyMarkdown?, true, _, _):
                addAnswer(copyMarkdown, at: index)
            default:
                break
            }
        }
        return messages
    }

    static func perform(
        _ action: Action, session: ComposerSession, pane: SessionPane?, workspace: Workspace?,
        present: @escaping (Presentation) -> Void, toast: @escaping (String) -> Void
    ) {
        switch action {
        case .closePane:
            session.onCloseRequested?()
        case .pasteImage:
            if !session.pasteImage(from: .general) { toast("The clipboard holds no image.") }
        case .agentOverview:
            guard let pane else { return }
            MainActor.assumeIsolated {
                pane.showAgentOverview(in: workspace)
            }
        case .inspector(let name):
            guard let pane else { return }
            MainActor.assumeIsolated {
                if workspace?.selectedPane === pane {
                    workspace?.dismissDockedConductorIfNeeded()
                }
                pane.inspectorState.restoreTab(rawValue: name)
                pane.inspectorState.reveal()
            }
        case .tree:
            guard let pane else { return }
            MainActor.assumeIsolated {
                ConversationTreePopup.present(
                    for: pane, in: session.textView?.window ?? workspace?.window, ghostty: workspace?.ghostty)
            }
        case .settings:
            MainActor.assumeIsolated { SettingsController.shared.show() }
        case .switchSession(let wanted):
            guard let workspace else { return }
            if session.isConductor || workspace.conductorPane?.composer === session {
                if let wanted, !wanted.isEmpty {
                    session.sendSessionCommand("/resume \(wanted)")
                } else {
                    toast("Use /resume <session-id> to resume a Conductor conversation for this profile.")
                }
                return
            }
            if let wanted {
                let hosted = workspace.sidebarList.projectGroups.flatMap(\.hostedSessions)
                let running = Set(hosted.map(\.info.id))
                // Running sessions match by host id too; saved ones by session id.
                let saved = workspace.resources.sessionHistory.allHistory.filter { !running.contains($0.id) }
                let candidates = hosted.map { (host: $0.host.hostID, session: $0.info.id, info: $0.info) }
                    + saved.map { (host: "", session: $0.id, info: $0) }
                switch attachTarget(wanted, among: candidates.map { (host: $0.host, session: $0.session) }) {
                case .found(let index): workspace.open(candidates[index].info)
                case .none: toast("No session \(wanted).")
                case .ambiguous: toast("\(wanted) matches several sessions: use more characters.")
                }
                return
            }
            MainActor.assumeIsolated { workspace.beginSessionSearch() }
        case .continueOutside(let outside):
            guard let workspace else { return }
            if outside.imported.isEmpty { toast("Copying from \(outside.label)…") }
            MainActor.assumeIsolated { workspace.continueOutside(outside, from: session) }
        case .runInTerminal(let command, let directory):
            workspace?.newTerminalTab(
                directory: directory, projectPath: pane.flatMap { workspace?.projectPath(for: $0) },
                reveal: true, input: command + "\n")
        case .newSession(let prompt):
            guard let workspace else { return }
            if session.isConductor || workspace.conductorPane?.composer === session {
                MainActor.assumeIsolated {
                    workspace.newConductorConversation(prompt: prompt)
                }
                return
            }
            // From a blank pane in the same folder, that pane is the new session
            // (`newSession` reuses it), so the prompt goes here. Never hijack another
            // blank pane that already holds an unsent draft.
            let fromBlank = pane?.isBlank == true
            guard let target = workspace.newSession(directory: pane?.projectPath ?? session.directory,
                                                    reuseDraft: false) else { return }
            // The new pane's composer queues it until its host is up.
            let composer = target.composer
            guard composer !== session || fromBlank else {
                return toast("Started a session; send the prompt there.")
            }
            _ = composer.submit(prompt)
        case .forkSession(let prompt):
            guard let workspace, let pane else { return }
            guard let target = workspace.forkTarget(for: pane) else {
                return toast("Nothing to fork yet: send a message first.")
            }
            let text = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            _ = workspace.forkSession(ForkRequest(
                target: target,
                prompt: text,
                switchToFork: text.isEmpty
            ))
        case .restartHost:
            session.triggerManualReopen()
        case .btw(let thread):
            session.openBtw(thread: thread)
        case .usage:
            MainActor.assumeIsolated { workspace?.showUsagePopover() }
        case .inspectFile(let path, let startLine, let endLine):
            guard let pane else {
                if !ExternalEditor.open(path: path, line: startLine) { toast("Could not open \(path).") }
                return
            }
            MainActor.assumeIsolated {
                pane.openFileInInspector(path: path, line: startLine, endLine: endLine)
            }
        case .setThinking(let display):
            if let hostID = session.hostID, !hostID.isEmpty {
                ThinkingVisibility.remember(display != .hidden, forHostID: hostID)
            }
            MainActor.assumeIsolated {
                pane?.transcriptScrollView?.transcriptDocumentView.setThinking(display)
            }
        case .todo(let text):
            guard let workspace else { return }
            guard MainActor.assumeIsolated({ TaskBoardVisibility.shared.enabled }) else {
                toast("/todo needs the Board: add it in Settings > Extensions.")
                return
            }
            let project = pane.map { workspace.projectPath(for: $0) } ?? session.directory
            if let text, !text.isEmpty {
                if let created = workspace.resources.taskBoard.addTask(title: text, projectPath: project) {
                    toast("Added to backlog (\(created.id)): \(created.title)")
                } else {
                    toast("Could not add task to backlog.")
                }
            } else {
                present(.sheet(title: "Project Tasks") { dismiss in
                    AnyView(TodoPickerSheet(
                        workspace: workspace,
                        projectPath: project,
                        currentPane: pane,
                        onDismiss: dismiss
                    ))
                })
            }
        case .browser:
            // The same button as in the title bar. A session is needed to share it with.
            guard let workspace, let pane, pane.composer === session, !session.isConductor else {
                return toast("Open a session first: the browser is shared with its agent.")
            }
            workspace.togglePanel(.live)
        }
    }

    enum AttachTarget: Equatable {
        case found(Int)
        case none
        case ambiguous
    }

    /// `/switch ID`, as `find_host` matches: an exact host or session id, else a
    /// prefix of exactly one of them. An empty host id never matches.
    static func attachTarget(_ wanted: String, among hosts: [(host: String, session: String)]) -> AttachTarget {
        if let exact = hosts.firstIndex(where: { (!$0.host.isEmpty && $0.host == wanted) || $0.session == wanted }) {
            return .found(exact)
        }
        let matches = hosts.indices.filter { hosts[$0].host.hasPrefix(wanted) || hosts[$0].session.hasPrefix(wanted) }
        switch matches.count {
        case 0: return .none
        case 1: return .found(matches[0])
        default: return .ambiguous
        }
    }

}
