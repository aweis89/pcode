import Combine
import SwiftUI

extension PCodeWorkspace {
    /// Eligibility is independent of files: a running pane can get its first edit
    /// while the Inbox is open. Use the same resolved activity as the sidebar.
    @MainActor
    func inProgressPane(sessionID: String) -> PCodeSessionPane? {
        guard !sessionID.isEmpty, let pane = panes.first(where: { $0.sessionID == sessionID }),
              isInProgress(pane, sessionID: sessionID) else { return nil }
        return pane
    }

    @MainActor
    func ownsSessionEdits(_ pane: PCodeSessionPane, sessionID: String) -> Bool {
        pane.sessionID == sessionID && panes.contains { $0 === pane }
            && pane.changesStore.editSessionID == sessionID
            && PCodeInProgressSnapshot.matchesIdentity(sessionID, composerID: pane.composer.state.sessionID,
                                                       hostSessionID: pane.hostStatus?.sessionID)
    }

    @MainActor
    fileprivate func isInProgress(_ pane: PCodeSessionPane, sessionID: String) -> Bool {
        let project = projectPath(for: pane)
        guard PCodeInProgressSnapshot.eligible(
            sessionID: sessionID, composerID: pane.composer.state.sessionID,
            hostSessionID: pane.hostStatus?.sessionID, activity: rowFacts.activity(for: .pane(pane)),
            hidden: resources.sessionHistory.hiddenFolders.contains(project),
            archived: resources.taskBoard.tasksByProject[project]?.contains { $0.archived && $0.sessionID == sessionID } == true
        ) else { return false }
        return !resources.sessionHistory.archivedHistory.contains { $0.id == sessionID }
    }
}

struct PCodeInProgressSnapshot: Identifiable, Equatable {
    let id: String
    let title: String
    let project: String
    let projectName: String
    let paths: [String]
    let added: Int
    let removed: Int
    let streaming: Bool

    static func eligible(
        sessionID: String, composerID: String?, hostSessionID: String?,
        activity: PCodeSessionPane.Activity, hidden: Bool, archived: Bool
    ) -> Bool {
        guard !sessionID.isEmpty, activity == .running, !hidden, !archived else { return false }
        return matchesIdentity(sessionID, composerID: composerID, hostSessionID: hostSessionID)
    }

    static func matchesIdentity(_ sessionID: String, composerID: String?, hostSessionID: String?) -> Bool {
        // During a handoff a pane and its host can temporarily name different sessions.
        return [composerID, hostSessionID].allSatisfy { $0 == nil || $0 == "" || $0 == sessionID }
    }

    init?(sessionID: String, title: String, project: String, projectName: String, files: [PCodeFileDiff]) {
        guard !sessionID.isEmpty, let first = files.first else { return nil }
        id = sessionID
        self.title = PCodeSessionInfo.isPlaceholderTitle(title) ? "Editing \(first.path)" : title
        self.project = project
        self.projectName = projectName
        paths = files.map(\.path)
        added = files.reduce(0) { $0 + $1.added }
        removed = files.reduce(0) { $0 + $1.removed }
        streaming = files.contains(where: \.isStreaming)
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [title, project, projectName, "In progress", "Running", streaming ? "Streaming preview" : ""]
            .contains { $0.localizedCaseInsensitiveContains(term) }
            || paths.contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

/// Observe only the running panes while this section is mounted. Never compare or
/// retain patches in view state; streaming can change them many times per second.
@MainActor
final class PCodeInProgressFeed: ObservableObject {
    struct Source: Equatable {
        let paneID: UUID
        let sessionID: String
        let title: String
        let project: String
        let projectName: String
        let store: PCodeSessionChangesStore

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.paneID == rhs.paneID && lhs.sessionID == rhs.sessionID && lhs.title == rhs.title
                && lhs.project == rhs.project && lhs.projectName == rhs.projectName && lhs.store === rhs.store
        }

        @MainActor func snapshot(_ files: [PCodeFileDiff]) -> PCodeInProgressSnapshot? {
            guard store.editSessionID == sessionID else { return nil }
            return PCodeInProgressSnapshot(sessionID: sessionID, title: title, project: project,
                                    projectName: projectName, files: files)
        }
    }

    @Published private(set) var snapshots: [UUID: PCodeInProgressSnapshot] = [:]
    private var subscriptions: [AnyCancellable] = []

    func observe(_ sources: [Source]) {
        subscriptions.removeAll()
        var current: [UUID: PCodeInProgressSnapshot] = [:]
        for source in sources {
            current[source.paneID] = source.snapshot(source.store.sessionFiles)
            source.store.$sessionFiles.dropFirst()
                .map { files in source.store.editSessionID == source.sessionID ? files : [] }
                .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
                .map { source.snapshot($0) }
                .removeDuplicates()
                .sink { [weak self] snapshot in self?.snapshots[source.paneID] = snapshot }
                .store(in: &subscriptions)
        }
        snapshots = current
    }
}

struct PCodeInProgressSection: View {
    @ObservedObject var workspace: PCodeWorkspace
    let query: String
    let open: (PCodeSessionPane) -> Void
    @ObservedObject private var titles: PCodePaneTitleSignal

    init(workspace: PCodeWorkspace, query: String, open: @escaping (PCodeSessionPane) -> Void) {
        self.workspace = workspace
        self.query = query
        self.open = open
        titles = workspace.paneTitles
    }

    private var sources: [PCodeInProgressFeed.Source] {
        var seen = Set<String>()
        return workspace.panes.compactMap { pane in
            guard let id = pane.sessionID, seen.insert(id).inserted,
                  workspace.isInProgress(pane, sessionID: id) else { return nil }
            return .init(paneID: pane.id, sessionID: id, title: workspace.displayTitle(for: pane),
                         project: workspace.projectPath(for: pane), projectName: workspace.projectName(for: pane),
                         store: pane.changesStore)
        }
    }

    var body: some View {
        PCodeInProgressList(inputs: sources, query: query) { source in
            guard let pane = workspace.inProgressPane(sessionID: source.sessionID),
                  pane.id == source.paneID, !pane.changesStore.sessionFiles.isEmpty else { return }
            open(pane)
        }
    }
}

/// Edit updates redraw just the list, not workspace eligibility and project lookups.
private struct PCodeInProgressList: View {
    let inputs: [PCodeInProgressFeed.Source]
    let query: String
    let open: (PCodeInProgressFeed.Source) -> Void
    @StateObject private var feed = PCodeInProgressFeed()

    var body: some View {
        let matches = inputs.filter { source in
            guard let snapshot = feed.snapshots[source.paneID], snapshot.id == source.sessionID else { return false }
            return snapshot.matches(query)
        }
        VStack(alignment: .leading, spacing: 8) {
            if !matches.isEmpty { Text("In progress").font(.headline) }
            ForEach(matches, id: \.paneID) { source in
                if let snapshot = feed.snapshots[source.paneID] {
                    PCodeInProgressCard(snapshot: snapshot) { open(source) }
                }
            }
        }
        .onChange(of: inputs, initial: true) { _, sources in feed.observe(sources) }
        .onDisappear { feed.observe([]) }
    }
}

struct PCodeInProgressCard: View {
    let snapshot: PCodeInProgressSnapshot
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label("Running", systemImage: "play.circle").foregroundStyle(Color.accentColor)
                        Text(snapshot.projectName).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if snapshot.streaming { Text("Streaming preview").foregroundStyle(.secondary) }
                    }.font(.caption.weight(.medium)).lineLimit(1)
                    Text(snapshot.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(snapshot.paths.count == 1 ? "1 file" : "\(snapshot.paths.count) files")
                        Text("+\(snapshot.added)").foregroundStyle(.green)
                        Text("−\(snapshot.removed)").foregroundStyle(.red)
                        if let path = snapshot.paths.first {
                            Text(path).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                    }.font(.caption.monospaced()).lineLimit(1)
                }
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Inspect live changes · \(snapshot.title)")
    }
}
