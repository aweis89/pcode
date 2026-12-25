import SwiftUI

/// One message to every running session: the draft, kept while its field is closed, and how
/// the last one went.
@MainActor
final class EveryoneMessage: ObservableObject {
    @Published var draft = ""
    @Published private(set) var outcome: String?

    var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    func sent(to count: Int, missed: Int) {
        if count > 0 { draft = "" }
        let outcome = Self.outcome(sent: count, missed: missed)
        self.outcome = outcome
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.outcome == outcome { self?.outcome = nil }
        }
    }

    /// Whether a session in this state is at work. One that finished and only flagged the user
    /// isn't: a message would start a new turn in it.
    nonisolated static func reaches(_ status: SidebarStatus.Resolution) -> Bool {
        switch status.activity {
        case .running: true
        case .waiting: !status.waitsOnFlagOnly
        case .idle: status.runningCommands > 0
        case .failed: false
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

extension SidebarStore {
    /// Every session at work, in any project or Space and whatever the sidebar is filtered to:
    /// a turn running or waiting on the user, or commands still going.
    var workingRows: [SidebarRow] {
        let facts = rowFacts()
        var seen: Set<String> = []
        return allProjectGroups.flatMap(\.visualRows).filter { row in
            guard seen.insert(row.key).inserted else { return false }
            return EveryoneMessage.reaches(facts.statusResolution(for: row))
        }
    }
}

extension Workspace {
    /// Send the draft to every session at work. Each reads it at its next step.
    @MainActor func messageEveryone() {
        let text = everyoneMessage.text
        guard !text.isEmpty else { return }
        let rows = sidebarList.workingRows
        // Those running in a plain terminal have no host to send through.
        let panes = rows.compactMap { row -> SessionPane? in
            guard case .pane(let pane) = row else { return attachInBackground(row) }
            if case .failed = pane.composer.connection { return nil }
            return pane
        }
        panes.forEach { $0.composer.submitNotice(text) }
        everyoneMessage.sent(to: panes.count, missed: rows.count - panes.count)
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
