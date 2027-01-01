import SwiftUI

extension Gateway {
    /// What marking `session` would make it: unread, read, or nil when it can't be marked.
    func unreadTarget(_ session: Session) -> Bool? {
        let group = statusGroup(of: session)
        if isUnread(session) {
            guard group == .unread || group == .pinned else { return nil }
            return (syncsRead ? status == .connected : session.mark != nil) ? false : nil
        }
        guard group == .read || group == .pinned, session.group != "needs",
              syncsRead, status == .connected else { return nil }
        return true
    }
}

/// Turn something about a session on or off.
struct SetSessionAction {
    var action: (Session, Bool) -> Void = { _, _ in }

    func callAsFunction(_ session: Session, _ on: Bool) { action(session, on) }
}

extension EnvironmentValues {
    /// Mark a session done or to do, and leave it when it was open and is done.
    @Entry var setSessionDone = SetSessionAction()
    /// Pin a session or unpin it, and say so when that fails.
    @Entry var setSessionPinned = SetSessionAction()
}

/// Mark a session done, or put it back in To Do. Nothing while that can't be decided.
struct DoneButton: View {
    let session: Session
    @Environment(Gateway.self) private var gateway
    @Environment(\.setSessionDone) private var setDone

    var body: some View {
        if let done = gateway.doneTarget(session) {
            Button(done ? "Mark Done" : "Move to To Do",
                   systemImage: done ? "checkmark.circle" : "arrow.uturn.backward") { setDone(session, done) }
        }
    }
}

/// Keep the same actions within reach when the sidebar is hidden or filtered.
struct SessionActionsMenu: View {
    let row: Session
    @Environment(Gateway.self) private var gateway
    @Environment(\.setSessionPinned) private var setPinned

    var body: some View {
        let connected = gateway.status == .connected
        DoneButton(session: row)
        if gateway.syncsPins, connected, row.host != row.id {
            let pinned = gateway.isPinned(row)
            Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                setPinned(row, !pinned)
            }
        }
        if row.state == "failed", row.group == "needs" {
            let cleared = gateway.isFailureCleared(row)
            Button(cleared ? "Restore Failure" : "Clear Failure",
                   systemImage: cleared ? "arrow.uturn.backward" : "checkmark.circle") {
                gateway.setFailureCleared(!cleared, for: row)
            }
        } else if let unread = gateway.unreadTarget(row) {
            Button(unread ? "Mark Unread" : "Mark Read",
                   systemImage: unread ? "envelope.badge" : "envelope.open") {
                unread ? gateway.markUnread(row) : gateway.markRead(row)
            }
        }
    }
}

struct SessionTitle: View {
    let session: String
    /// Nil when it can't be forked.
    var fork: (() -> Void)?
    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let row = gateway.sessions.first { $0.isNamed(session) }
        // The Mac has no title for it until its first turn is under way.
        let origin = row?.isUnsaved == false ? nil : gateway.origin(of: session)
        let title = origin?.title ?? row?.title ?? "Session"
        let project = origin.flatMap(gateway.project(of:)) ?? row?.project
        Menu {
            if let row {
                Section(title) {
                    SessionActionsMenu(row: row)
                    if let fork {
                        Button("Fork Session", systemImage: "arrow.triangle.branch", action: fork)
                            .disabled(gateway.status != .connected)
                            .accessibilityIdentifier("fork session")
                    }
                }
                Section {
                    Label(project ?? row.project, systemImage: "folder")
                    if let branch = row.branch { Label(branch, systemImage: "arrow.triangle.branch") }
                }
            }
            if let server = store.selected { Label(server.name, systemImage: "desktopcomputer") }
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 3) {
                    if let server = store.selected {
                        MachineMark(state: gateway.state(of: server)).scaleEffect(0.8)
                    }
                    if let row, origin == nil {
                        if row.group == "needs", gateway.group(of: row) == .needs {
                            if row.state == "failed" {
                                Label("Failed", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                            } else if gateway.question(for: session) != nil {
                                Label("Question", systemImage: "questionmark.circle.fill").foregroundStyle(Color.accentColor)
                            } else if !gateway.isQuestionSettled(row) {
                                Label("Needs You", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                            }
                        }
                        Text([row.project, row.branch].compactMap { $0 }.joined(separator: " · "))
                            .truncationMode(.middle)
                    } else if let project {
                        Text(project).truncationMode(.middle)
                    } else if let server = store.selected {
                        Text(server.name)
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    if let row, gateway.isPinned(row) {
                        Image(systemName: "pin.fill").font(.caption2).accessibilityLabel("Pinned")
                    }
                    Text(title).font(.headline)
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
            }
            // A principal Menu otherwise takes its ideal width under the phone's toolbar buttons.
            .frame(maxWidth: sizeClass == .compact ? 150 : 380)
            .lineLimit(1)
            .foregroundStyle(.primary)
            .labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("session actions")
    }
}
