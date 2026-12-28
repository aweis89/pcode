import AppKit
import SwiftUI

extension MemoryEntry.Scope {
    /// Where the memory applies, for a caption.
    func label(profileName: (UUID) -> String?) -> String {
        switch self {
        case .shared: "Every project"
        case .profile(let id): "Every project in \(UUID(uuidString: id).flatMap(profileName) ?? "a deleted profile")"
        case .project(let path): (path as NSString).lastPathComponent
        }
    }
}

/// The title bar's request button: there only while an agent wants something remembered.
struct MemoryButton: View {
    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject var workspace: Workspace

    var body: some View {
        let pending = center.pending
        let here = pending.filter { $0.sourceSession == workspace.selectedPane?.sessionID }.count
        let presented = Binding(
            get: { center.presenter == ObjectIdentifier(workspace) },
            set: { center.setPresented($0, by: workspace) })
        let help = Self.help(count: pending.count, here: here)
        Button { presented.wrappedValue.toggle() } label: {
            Image(systemName: "brain")
                .font(ChromeStyle.titleBarIconFont)
                .frame(width: ChromeStyle.titleBarIconWidth, height: ChromeStyle.titleBarControlHeight)
                .overlay(alignment: .topTrailing) {
                    if let label = Unread.badgeLabel(pending.count) {
                        Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(Color.pcodeOnAccent)
                            .padding(.horizontal, 3).frame(minWidth: 13, minHeight: 13)
                            .background(Color.accentColor, in: Capsule())
                            .offset(x: 1, y: 0)
                    }
                }
                .contentShape(Rectangle())
        }
        // Lit when the session on screen is the one asking; the badge alone means another is.
        .buttonStyle(TitleBarButtonStyle(active: presented.wrappedValue, accented: here > 0))
        .help(help)
        .accessibilityLabel(help)
        .popover(isPresented: presented) { MemoryRequestsView(workspace: workspace) }
    }

    static func help(count: Int, here: Int) -> String {
        let requests = "\(count) memory request\(count == 1 ? "" : "s")"
        return here > 0 && count > here ? "\(requests), \(here) from this session"
            : here > 0 ? "\(requests) from this session" : requests
    }
}

/// Requests waiting for the user, the selected session's first.
struct MemoryRequestsView: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        let session = workspace.selectedPane?.sessionID
        let here = center.pending.filter { $0.sourceSession == session }
        let others = center.pending.filter { $0.sourceSession != session }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Memory requests").font(.headline)
                Spacer()
                Button("All Memory…") {
                    center.setPresented(false, by: workspace)
                    DispatchQueue.main.async { SettingsController.shared.show(tab: MemorySettingsPane.tab) }
                }
                .controlSize(.small)
            }
            if here.isEmpty, others.isEmpty {
                Text("Nothing is waiting for you.").foregroundStyle(.secondary)
            } else {
                Text("Agents carry on while these wait. An approved one reaches sessions with their next message.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    let preferred = workspace.activeWindowProjectPath
                        .map { profiles.profile(forProject: $0).id }
                    let profileID = MemoryEntry.reviewProfileID(
                        for: center.pending,
                        currentProfileID: workspace.conductorProfileID,
                        preferredProfileID: preferred,
                        profiles: profiles.profiles,
                        projectProfile: { profiles.profile(forProject: $0) })
                    center.setPresented(false, by: workspace)
                    DispatchQueue.main.async { workspace.reviewMemoryRequests(forProfile: profileID) }
                } label: {
                    Label("Review with Conductor", systemImage: Conductor.systemImage)
                }
                .controlSize(.small)
                .disabled(workspace.isConductorRunning)
                .help(workspace.isConductorRunning
                    ? "Conductor is busy with another turn"
                    : "Ask Conductor to analyze pending requests, clear stale ones, and summarize the rest")
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        section("From this session", here)
                        section(here.isEmpty ? nil : "From other sessions", others)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            MemoryNotice()
        }
        .padding(14)
        .frame(width: 400)
        .onDisappear { center.clearNotice() }
    }

    @ViewBuilder private func section(_ title: String?, _ entries: [MemoryEntry]) -> some View {
        if !entries.isEmpty {
            if let title { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            ForEach(entries) { entry in
                MemoryRequestCard(
                    entry: entry, currentSession: workspace.selectedPane?.sessionID,
                    openSession: { id in
                        center.setPresented(false, by: workspace)
                        _ = workspace.openSessionFromNotification(sessionID: id, allowWorkspaceFallback: false)
                    },
                    ask: {
                        center.setPresented(false, by: workspace)
                        workspace.askAbout(entry)
                    })
            }
        }
    }
}

/// One request: what would change, where it applies, who asked, and the two answers.
struct MemoryRequestCard: View {
    let entry: MemoryEntry
    /// The session on screen, which needs no button to open it.
    var currentSession: String?
    let openSession: (String) -> Void
    let ask: () -> Void
    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(actionLabel).fontWeight(.medium)
                Text("·")
                Text(entry.scope.label { profiles.profile(id: $0)?.name })
                if !entry.sourceProject.isEmpty, entry.scope != .project(entry.sourceProject) {
                    Text("· from \((entry.sourceProject as NSString).lastPathComponent)")
                }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if entry.action == .update, let old = center.target(of: entry) {
                Text(old.body.isEmpty ? old.title : "\(old.title)\n\(old.body)")
                    .strikethrough().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(entry.title).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
            if !entry.body.isEmpty {
                Text(entry.action == .remove ? "Why: \(entry.body)" : entry.body)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !entry.sourceSession.isEmpty, entry.sourceSession != currentSession {
                    Button("Open Session") { openSession(entry.sourceSession) }.buttonStyle(.link)
                }
                MemoryAskButton(ask: ask)
                Spacer()
                Button("Decline") { center.decline(entry) }
                Button("Approve") { center.approve(entry) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .disabled(center.busy.contains(entry.id))
        }
        .textSelection(.enabled)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private var actionLabel: String {
        switch entry.action {
        case .add: "Remember"
        case .update: "Change"
        case .remove: "Forget"
        }
    }
}

/// Asks the session that filed a memory about it (`Workspace.askAbout`).
struct MemoryAskButton: View {
    let ask: () -> Void

    var body: some View {
        Button("Ask About This", action: ask)
            .buttonStyle(.link)
            .help("Ask in a side thread of the session that filed it, or in a new session if that one is gone")
    }
}

/// What the last change did, with Undo, or why it failed.
struct MemoryNotice: View {
    @ObservedObject private var center = MemoryCenter.shared

    var body: some View {
        if let failure = center.failure {
            Text(failure).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        } else if let change = center.lastChange {
            HStack {
                Text(change.text).lineLimit(1).truncationMode(.tail)
                Spacer()
                Button("Undo") { center.undo() }.controlSize(.small).disabled(center.busy.contains(change.id))
            }
            .font(.callout).foregroundStyle(.secondary)
        }
    }
}
