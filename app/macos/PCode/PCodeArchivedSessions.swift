import SwiftUI

/// Archived sessions: `pcode --archive-session` sets `archived_at` in a session's
/// `session.json`, which drops it from the sidebar, recents and the board. The
/// sheet here lists them with Restore and a real, confirmed delete.
enum PCodeSessionCommand: Equatable {
    case archive
    case unarchive
    case delete

    /// The `pcode` flag that does it; each refuses a session open in a process.
    var flag: String {
        switch self {
        case .archive: return "--archive-session"
        case .unarchive: return "--unarchive-session"
        case .delete: return "--delete-session"
        }
    }

    var failureTitle: String {
        switch self {
        case .archive: return "Couldn't archive the session"
        case .unarchive: return "Couldn't restore the session"
        case .delete: return "Couldn't delete the session"
        }
    }
}

enum PCodeArchivedSessions {
    /// Sessions whose label, directory or ID prefix contains every word of `query`.
    static func matching(_ infos: [PCodeSessionInfo], query: String) -> [PCodeSessionInfo] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return infos }
        return infos.filter { info in
            let haystack = "\(info.label) \(info.projectPath) \(info.workspace)".lowercased()
            return words.allSatisfy { word in
                haystack.contains(word) || info.id.lowercased().hasPrefix(word)
            }
        }
    }

    /// "pcode · archived 3h ago": where it ran and when it was archived.
    static func subtitle(
        _ info: PCodeSessionInfo,
        now: Date = Date(),
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String {
        let folder = PCodeProjectGroup.displayName(forPath: info.projectPath, profileName: profileName)
        let worktree = info.worktreeName.map { " (\($0))" } ?? ""
        let archived = info.archivedAt
            .flatMap(PCodeTime.parseISO8601)
            .flatMap { PCodeTime.relative($0, now: now) }
            .map { $0 == "now" ? "archived just now" : "archived \($0) ago" }
        return [folder + worktree, archived].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

/// The sidebar's quiet last line, shown while anything is archived.
struct PCodeArchivedSessionsFooter: View {
    let count: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "archivebox")
                    .font(.system(size: 9.5, weight: .medium))
                Text("Archived")
                Text("·")
                Text("\(count)")
                    .monospacedDigit()
                Spacer(minLength: 0)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            .lineLimit(1)
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show archived sessions")
        .accessibilityLabel("Archived sessions, \(count)")
    }
}

/// Archived sessions, newest first, each with Restore and Delete Permanently….
struct PCodeArchivedSessionsSheet: View {
    let workspace: PCodeWorkspace
    @ObservedObject private var history: PCodeHistoryStore
    /// Each row names its project by profile.
    @ObservedObject private var profiles = PCodeProfileStore.shared
    @State private var query = ""

    init(workspace: PCodeWorkspace) {
        self.workspace = workspace
        history = workspace.resources.sessionHistory
    }

    var body: some View {
        let shown = PCodeArchivedSessions.matching(history.archivedHistory, query: query)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Archived Sessions")
                    .font(.headline)
                Spacer()
                TextField("Filter", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            Text("Archived sessions and their board tasks are hidden, not removed. Restore one to list it again.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if shown.isEmpty {
                Text(history.archivedHistory.isEmpty ? "Nothing is archived." : "No archived session matches.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(shown) { info in
                    row(info)
                }
                .listStyle(.inset)
            }
            HStack {
                Spacer()
                Button("Done") { workspace.showingArchivedSessions = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }

    private func row(_ info: PCodeSessionInfo) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(PCodeArchivedSessions.subtitle(
                        info,
                        now: context.date,
                        profileName: { profiles.profile(id: $0)?.name }
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Restore") { workspace.restore(info: info) }
            Button("Delete Permanently…", role: .destructive) { workspace.confirmDelete(info: info) }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Reveal Directory in Finder") { PCodeSystemActions.reveal(info.workspace) }
            Button("Copy Session ID") { PCodeSystemActions.copy(info.id) }
        }
    }
}
