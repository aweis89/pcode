import SwiftUI

/// Kept separate from Inbox attention and Board projections. This view (and
/// therefore its task) exists only while Session work is selected.
struct PCodePastPRSection: View {
    @ObservedObject var workspace: PCodeWorkspace
    let query: String
    let open: (PCodePastPR) -> Void

    @State private var revision = 0
    @State private var progress = PCodePRHistory.Progress()
    @State private var loading = true
    @State private var checks: [PCodePastPR.CheckID: PCodePastPR.Check] = [:]

    private struct Inputs: Equatable {
        let revision: Int
        let hidden: Set<String>
        let excluded: Set<String>
        let live: Set<String>
    }

    private var inputs: Inputs {
        var excluded = Set(workspace.tasksByProject.values.joined().filter(\.archived).map(\.sessionID))
        for pane in workspace.panes {
            let activity = workspace.activity(for: .pane(pane))
            if let id = pane.sessionID, activity == .running || activity == .waiting { excluded.insert(id) }
        }
        for (id, host) in workspace.detachedHostStatuses where host.isWorking || host.waitingForUser {
            excluded.insert(id)
        }
        return Inputs(revision: revision, hidden: workspace.hiddenFolders, excluded: excluded,
                      live: Set(workspace.reviewItems.values.compactMap { PCodePastPR.liveID($0.snapshot) }))
    }

    private func refresh() {
        checks.removeAll()
        revision &+= 1
    }

    var body: some View {
        let key = inputs
        let rows = progress.rows.filter { row in
            guard !key.live.contains(row.id), !key.hidden.contains(row.project),
                  !key.excluded.contains(row.sessionID),
                  workspace.savedSession(row.sessionID)?.normalizedProjectPath == row.project else { return false }
            return query.isEmpty || row.matches(query, check: checks[row.checkID])
        }
        LazyVStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Past pull requests").font(.headline)
                Spacer()
                if loading {
                    if progress.remaining > 0 {
                        Text("\(progress.remaining) sessions left").font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView().controlSize(.small)
                } else {
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh pull request status")
                        .accessibilityLabel("Refresh pull request status")
                }
            }
            if progress.failed {
                Text("Some saved sessions couldn’t be searched. Refresh to retry.").foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                Text(loading ? "Searching saved sessions…" :
                     (query.isEmpty ? "No past pull requests found." : "No matching past pull requests."))
                    .foregroundStyle(.secondary)
            } else {
                if rows.contains(where: { checks[$0.checkID]?.isSavedLink == true }) {
                    Text("Saved links have no live status. Checking GitHub requires folder trust for the project.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(rows) { row in
                    PCodePastPRCard(row: row, check: checks[row.checkID]) { open(row) }
                }
            }
        }
        .padding(.top, 6)
        .onReceive(workspace.allHistoryChanged) { revision &+= 1 }
        .onChange(of: workspace.hiddenFolders) { _, hidden in
            checks = checks.filter { !hidden.contains($0.key.project) }
        }
        .onReceive(NotificationCenter.default.publisher(for: PCodeFolderTrust.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
        .task(id: key) {
            loading = true
            await PCodePRHistory.shared.scan(workspace.allHistory, hidden: key.hidden, excluded: key.excluded) { update in
                guard !Task.isCancelled, revision == key.revision else { return }
                progress = update
            }
            guard !Task.isCancelled, key == inputs else { return }
            let visible = progress.rows.filter { !key.live.contains($0.id) }
            let ids = Set(visible.map(\.checkID))
            checks = checks.filter { ids.contains($0.key) }
            let missing = visible.filter { checks[$0.checkID] == nil }
            await PCodePRHistory.shared.check(missing, current: { key == inputs }) { update in
                guard !Task.isCancelled, key == inputs else { return }
                checks.merge(update) { _, new in new }
            }
            if !Task.isCancelled { loading = false }
        }
    }
}

private extension PCodePastPR {
    func matches(_ query: String, check: Check?) -> Bool {
        let status = check?.status
        return [label, project, id, status?.title, status?.branch, status?.base, check?.label]
            .contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }
}

private extension PCodePastPR.Check {
    var isSavedLink: Bool {
        if case .untrusted = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .untrusted: return "Saved link"
        case .unavailable: return "Status unavailable"
        case .live(let status): return status.label
        }
    }

    var tint: Color {
        switch status?.state {
        case .merged: return .purple
        case .open where status?.isDraft == false: return .green
        case .closed: return .red
        default: return .secondary
        }
    }
}

private struct PCodePastPRCard: View {
    let row: PCodePastPR
    let check: PCodePastPR.Check?
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Link(destination: row.url) {
                    HStack(spacing: 4) {
                        Text("\(row.repo)#\(row.number)").lineLimit(1).truncationMode(.middle)
                        Image(systemName: "arrow.up.right").font(.caption)
                    }
                }.help(row.url.absoluteString)
                Spacer()
                Text(check?.label ?? "Checking…").font(.caption.weight(.medium))
                    .foregroundStyle(check?.tint ?? .secondary).fixedSize()
            }
            if let status = check?.status {
                if !status.title.isEmpty { Text(status.title).fontWeight(.medium).lineLimit(2) }
                if !status.branch.isEmpty {
                    Text(status.base.isEmpty ? status.branch : "\(status.branch) → \(status.base)")
                        .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(row.label).lineLimit(1).help(row.label)
                Spacer()
                Text(row.recorded, format: .relative(presentation: .numeric, unitsStyle: .abbreviated)).fixedSize()
                Button("Open session", action: open).buttonStyle(.borderless).fixedSize()
                    .help("Open session: \(row.label)")
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
