import AppKit
import SwiftUI

/// Both arrays are value snapshots from the same main-actor turn. Keep the
/// individual edits: an aggregate can have a mixture of parsed and deferred hunks.
struct PCodeInProgressDiffSnapshot: Sendable {
    let files: [PCodeFileDiff]
    private let edits: [PCodeFileDiff]

    @MainActor
    init(store: PCodeSessionChangesStore?) {
        files = store?.sessionFiles ?? []
        edits = store?.sessionStreamEdits ?? []
    }

    func index(preserving path: String?) -> Int {
        files.firstIndex { $0.path == path } ?? 0
    }

    func differs(from latest: [PCodeFileDiff]) -> Bool {
        // Opening the inspector can populate hunks without changing any edits.
        !files.elementsEqual(latest) { a, b in
            a.path == b.path && a.callIDs == b.callIDs && a.editCount == b.editCount
                && a.isStreaming == b.isStreaming && a.truncated == b.truncated
                && a.added == b.added && a.removed == b.removed && a.rawPatch == b.rawPatch
        }
    }

    func preparedFiles() -> [PCodeFileDiff] {
        let byPath = Dictionary(grouping: edits, by: \.path)
        return files.map { file in
            let history = byPath[file.path] ?? []
            var hunks: [PCodeDiffHunk] = []
            for edit in history where !edit.isStreaming {
                if !edit.hunks.isEmpty {
                    hunks += edit.hunks
                } else if !edit.rawPatch.isEmpty {
                    hunks += PCodeDiffParser.parseHunks(
                        edit.rawPatch, idPrefix: edit.id, computeIntraline: edit.rawPatch.utf8.count < 100_000
                    )
                }
            }
            // The store aggregates only the latest active preview per path.
            if let preview = history.last(where: \.isStreaming) { hunks += preview.hunks }
            // No absolutePath: expanding a context gap would read the live worktree.
            return PCodeFileDiff(
                id: file.id, path: file.path, kind: file.kind, added: file.added, removed: file.removed,
                hunks: hunks, rawPatch: file.rawPatch, lastModifiedAt: file.lastModifiedAt,
                editCount: file.editCount, isStreaming: file.isStreaming, truncated: file.truncated,
                callIDs: file.callIDs, language: file.language
            )
        }
    }
}

struct PCodeInProgressView: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    let sessionID: String
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var snapshot: PCodeInProgressDiffSnapshot
    @State private var generation = 0
    @State private var displayedGeneration = -1
    @State private var files: [PCodeFileDiff] = []
    @State private var index = 0
    @State private var hasChanges = false

    init(workspace: PCodeWorkspace, pane: PCodeSessionPane, sessionID: String) {
        self.workspace = workspace
        self.pane = pane
        self.sessionID = sessionID
        let valid = pane.sessionID == sessionID && workspace.panes.contains { $0 === pane }
        _title = State(initialValue: valid ? workspace.displayTitle(for: pane) : sessionID)
        _snapshot = State(initialValue: PCodeInProgressDiffSnapshot(store: valid ? pane.changesStore : nil))
    }

    private var attached: Bool {
        pane.sessionID == sessionID && workspace.panes.contains { $0 === pane }
    }

    private var running: Bool {
        attached && workspace.inProgressPane(sessionID: sessionID) === pane
    }

    var body: some View {
        let screen = (workspace.window?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1200, height: 900)
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            Group {
                if displayedGeneration < 0 {
                    ProgressView()
                } else if files.isEmpty {
                    Text("No session edits in this snapshot.").foregroundStyle(.secondary)
                } else {
                    PCodeReviewFiles(files: files, selection: $index) { PCodeWorkspace.copy($0) }
                        .id(displayedGeneration)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: min(980, screen.width * 0.85), maxWidth: .infinity,
               minHeight: min(680, screen.height * 0.76), maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(pane.changesStore.$sessionFiles) { latest in
            if attached && !hasChanges && snapshot.differs(from: latest) { hasChanges = true }
        }
        .task(id: generation) {
            let captured = snapshot
            let prepared = await Task.detached(priority: .userInitiated) { captured.preparedFiles() }.value
            guard !Task.isCancelled else { return }
            index = captured.index(preserving: files.indices.contains(index) ? files[index].path : nil)
            files = prepared
            displayedGeneration = generation
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).font(.title2)
                .keyboardShortcut(.cancelAction).accessibilityLabel("Close")
            VStack(alignment: .leading, spacing: 2) {
                Text("Session edit history · \(title)").font(.headline).help(title)
                Text("Read-only snapshot, not a net Git diff · ⌘L copies a reference")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if attached {
                if !running {
                    Text(pane.activity == .waiting ? "Waiting for input" : pane.activity == .failed ? "Turn failed" : "Turn finished")
                        .foregroundStyle(.secondary)
                    if let item = workspace.currentReviewForInspection(sessionID: sessionID), item.id == sessionID {
                        Button("Open Review") { openReview(item) }
                    }
                }
                if hasChanges { Text("New edits").foregroundStyle(.secondary) }
                Button("Refresh") {
                    guard attached else { return }
                    snapshot = PCodeInProgressDiffSnapshot(store: pane.changesStore)
                    generation += 1
                    hasChanges = false
                }.disabled(!hasChanges || generation != displayedGeneration)
            } else {
                Text("Session unavailable").foregroundStyle(.secondary)
            }
        }.lineLimit(1)
    }

    private func openReview(_ item: PCodeReviewItem) {
        let selection = PCodeReviewSelection(item: item)
        guard attached, !running, selection.isCurrent(workspace.currentReviewForInspection(sessionID: sessionID)) else { return }
        workspace.inProgressTarget = nil
        DispatchQueue.main.async {
            guard attached, !running, workspace.inProgressTarget == nil, workspace.reviewTarget == nil,
                  selection.isCurrent(workspace.currentReviewForInspection(sessionID: sessionID)) else { return }
            workspace.showReview(sessionID: sessionID)
        }
    }
}
