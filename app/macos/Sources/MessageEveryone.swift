import SwiftUI

/// One message to every running session: the draft, kept while its field is closed, and how
/// the last one went.
@MainActor
final class EveryoneMessage: ObservableObject {
    @Published var draft = ""
    @Published private(set) var outcome: String?

    var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    func sent(to count: Int, missed: Int) {
        let outcome = Self.outcome(sent: count, missed: missed)
        self.outcome = outcome
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.outcome == outcome { self?.outcome = nil }
        }
    }

    nonisolated static func outcome(sent: Int, missed: Int) -> String {
        let reached = sent == 0 ? "Not sent" : "Sent to \(sent)"
        return missed == 0 ? reached : "\(reached), couldn’t reach \(missed)"
    }

    nonisolated static func placeholder(_ count: Int) -> String {
        switch count {
        case 0: "No sessions are running"
        case 1: "Message the running session"
        default: "Message all \(count) running sessions"
        }
    }
}

extension SidebarRowFacts {
    /// Whether the session is in a turn, or has commands still going. Not what its row shows:
    /// a flag, a failure or a paused browser tab can be all that is left of a finished turn,
    /// and a message would start a new one, or can hide commands that still run. Waiting for
    /// the user isn't enough either: `/login` and `/env set` ask outside a turn, and a turn
    /// that asks still counts as working.
    func isAtWork(_ row: SidebarRow) -> Bool {
        var host = row.sessionID.flatMap { hosts[$0] }
        if case .pane(let pane) = row {
            if pane.activity == .running || pane.composer.state.hasActiveTurn { return true }
            host = pane.hostStatus ?? host
        }
        if case .hosted(let hosted) = row { host = hosted.host }
        guard let host else { return activity(for: row) == .running }
        return host.isWorking || host.runningCommands > 0
    }
}

extension SidebarStore {
    /// Every session at work, in any project or Space and whatever the sidebar is filtered to:
    /// a turn running or waiting on the user, or commands still going.
    var workingRows: [SidebarRow] {
        let facts = rowFacts()
        var seen: Set<String> = []
        return allProjectGroups.flatMap(\.visualRows).filter { row in
            guard seen.insert(row.key).inserted else { return false }
            return facts.isAtWork(row)
        }
    }
}

extension Workspace {
    /// Whether ⌘Return in `pane`'s editor goes to everyone: only in the running grid's focused
    /// tile, not in Conductor or a Peek card over the grid.
    func sendsToEveryone(from pane: SessionPane) -> Bool {
        pane.id == selected && runningGrid?.contains(pane.id) == true
    }

    /// Send the bar's draft to every session at work.
    @MainActor func messageEveryone() {
        if messageEveryone(everyoneMessage.text) { everyoneMessage.draft = "" }
    }

    /// Send `text` to every session at work, which reads it at its next step. Returns whether
    /// it went to any.
    @MainActor func messageEveryone(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let rows = sidebarList.workingRows
        // Those running in a plain terminal have no host to send through.
        let panes = rows.compactMap { row -> SessionPane? in
            guard case .pane(let pane) = row else { return attachInBackground(row) }
            if case .failed = pane.composer.connection { return nil }
            return pane
        }
        panes.forEach { $0.composer.submitNotice(text) }
        everyoneMessage.sent(to: panes.count, missed: rows.count - panes.count)
        return !panes.isEmpty
    }
}

extension ComposerSession {
    /// A message to every running session joins this one's turn whatever its send mode is, and
    /// is no sign that the user read or came back to it (`noteUserSubmit`). Until the host is
    /// attached it waits, and is dropped if the work it was for has ended by then.
    func submitNotice(_ text: String) {
        let item = Outgoing.submit(text: text, mode: SendMode.steering.rawValue)
        if connection == .attached { return send(item) }
        // On main later: `connection` is announced before the host's state is taken in.
        $connection.receive(on: DispatchQueue.main).first { [weak self] _ in
            guard let self else { return true }
            if case .failed = connection { return true }
            return connection == .attached
        }.sink { [weak self] _ in
            guard let self, connection == .attached, state.hasActiveTurn || state.jobCount > 0 else { return }
            send(item)
        }.store(in: &heldNotices)
    }

    /// ⌘Return in the running grid: the draft goes to every running session, not just this one.
    func sendDraftToEveryone(through workspace: Workspace) {
        let draft = editor.textView.string
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard ModelComparison.isPrompt(text, catalog: completion.catalog) else {
            return showToast("Only a message can go to every session, not a command.")
        }
        guard !quotesKeepDraftHere() else { return }
        guard MainActor.assumeIsolated({ workspace.messageEveryone(text) }) else {
            return showToast("No running session to send it to.")
        }
        history.send(draft)
        noteDictationSent(draft)
        clearDraft()
    }

    /// The editor's ghost text while the running grid is open: its phrase, then how to reach
    /// every session.
    static func gridPlaceholder(_ placeholder: String) -> String {
        placeholder.prefix { $0 != "…" } + "… ⌘↩ sends to all"
    }
}

/// The field and its Send button, across the top of the grid and in the sidebar's popover.
struct MessageEveryoneField: View {
    let workspace: Workspace
    /// Publishes when a session anywhere starts or stops.
    @ObservedObject private var list: SidebarStore
    @ObservedObject private var message: EveryoneMessage
    /// In the popover: takes the keyboard at once, and says how it went on the line below.
    private let inPopover: Bool
    private let onEscape: () -> Void
    @FocusState private var focused: Bool

    init(workspace: Workspace, inPopover: Bool = false, onEscape: @escaping () -> Void) {
        self.workspace = workspace
        list = workspace.sidebarList
        message = workspace.everyoneMessage
        self.inPopover = inPopover
        self.onEscape = onEscape
    }

    var body: some View {
        if inPopover {
            VStack(alignment: .leading, spacing: 8) {
                field
                Text(message.outcome ?? "Goes to every project. Each session reads it at its next step, without stopping.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }
        } else {
            field
        }
    }

    private var field: some View {
        let count = list.workingRows.count
        let canSend = count > 0 && !message.text.isEmpty
        return HStack(spacing: 8) {
            Image(systemName: "megaphone")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            TextField(EveryoneMessage.placeholder(count), text: $message.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...6)
                .focused($focused)
                .onKeyPress(.return, phases: .down) { press in
                    // Shift+Return keeps typing on a new line.
                    guard !press.modifiers.contains(.shift) else { return .ignored }
                    if canSend { workspace.messageEveryone() }
                    return .handled
                }
                .onKeyPress(.escape) {
                    onEscape()
                    return .handled
                }
            if !inPopover, let outcome = message.outcome {
                Text(outcome).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize()
            }
            Button { workspace.messageEveryone() } label: { ComposerSendGlyph(filled: canSend) }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Send to every running session, in every project. Each reads it at its next step, without stopping.")
                .accessibilityLabel("Send to every running session")
        }
        .padding(.leading, 12)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .overlay {
            RoundedRectangle(cornerRadius: ChromeStyle.panelCornerRadius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(focused ? 0.55 : 0.2), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .onAppear { if inPopover { focused = true } }
    }
}

/// Opens the field from the sidebar's Running line.
struct MessageEveryoneButton: View {
    let workspace: Workspace
    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: showing ? "megaphone.fill" : "megaphone")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(showing ? Color.accentColor : hovering ? Color.primary.opacity(0.9) : .secondary)
                .frame(width: RunningGridButton.width, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Message all running sessions")
        .accessibilityLabel("Message all running sessions")
        .popover(isPresented: $showing, arrowEdge: .trailing) {
            MessageEveryoneField(workspace: workspace, inPopover: true) { showing = false }
                .padding(10)
                .frame(width: 460)
        }
    }
}

/// What the sidebar's Running line offers for all its sessions at once.
struct RunningControls: View {
    static let width = RunningGridButton.width * 2
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 0) {
            MessageEveryoneButton(workspace: workspace)
            RunningGridButton(workspace: workspace)
        }
    }
}
