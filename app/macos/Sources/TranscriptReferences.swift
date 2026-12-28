import AppKit

/// Which paths, task IDs and commit hashes the answers on screen mention are real, so those
/// can be underlined. Checked off the main thread once a row is mounted, never while drawing or
/// rendering: until then, and for anything that turns out to be nothing, the text is plain.
/// The underline is drawn over laid-out text, so its arrival moves nothing.
@MainActor
final class TranscriptReferences {
    /// How long a path that isn't there is left before it is looked for again.
    static let missLifetime: TimeInterval = 30

    private(set) var confirmed: Set<URL> = []
    private var askedAt: [URL: Date] = [:]
    private var directories: [String] = []

    /// Those of `markers` due a check. Asking marks them asked.
    func due(_ markers: Set<URL>, directories: [String], now: Date = Date()) -> Set<URL> {
        if directories != self.directories {
            // Another workspace: the same path can be another file there, or none.
            self.directories = directories
            confirmed = []
            askedAt = [:]
        }
        let due = markers.filter { marker in
            !confirmed.contains(marker)
                && (askedAt[marker].map { now.timeIntervalSince($0) >= Self.missLifetime } ?? true)
        }
        for marker in due { askedAt[marker] = now }
        return due
    }

    /// False when nothing changed, or `directories` is no longer where the session works.
    func confirm(_ found: Set<URL>, directories: [String]) -> Bool {
        guard directories == self.directories, !found.isSubset(of: confirmed) else { return false }
        confirmed.formUnion(found)
        return true
    }
}

extension TranscriptDocumentView {
    /// Underline what is known to be real in `row`, and look into the rest.
    func checkReferences(in row: any TranscriptRowHosting) {
        let markers = row.referenceMarkers
        guard !markers.isEmpty else { return }
        let directories = pathLinkBaseDirectories
        let due = references.due(markers, directories: directories)
        row.showReferences(references.confirmed)
        guard !due.isEmpty else { return }

        let paths = due.filter(PathLink.isMarker)
        // The board is in memory. A hash shaped like a task ID can still be a commit.
        let tasks = due.filter { TaskLink.taskID(from: $0).map(hasTaskLink(id:)) ?? false }
        let hashes = onOpenCommit == nil ? [:] : Dictionary(
            due.subtracting(tasks).compactMap { url in CommitLink.hash(from: url).map { ($0, url) } },
            uniquingKeysWith: { first, _ in first })
        Task { [weak self] in
            async let files = Task.detached(priority: .utility) {
                paths.filter { PathLink.resolve($0, baseDirectories: directories) != nil }
            }.value
            var commits: Set<String> = []
            if !hashes.isEmpty, let directory = directories.first {
                commits = await CommitLookup.shared.check(Set(hashes.keys), in: directory)
            }
            let found = await files.union(tasks).union(commits.compactMap { hashes[$0] })
            guard let self, self.references.confirm(found, directories: directories) else { return }
            self.showReferencesInMountedRows()
        }
    }

    /// The answer row (prose or a table) at `docPoint`, and its item's ID.
    func mountedAnswerRow(at docPoint: CGPoint) -> (id: String, row: any TranscriptRowHosting)? {
        guard let index = rowIndex(under: docPoint), [.prose, .table].contains(items[index].kind),
              let row = mountedViews[items[index].id] else { return nil }
        return (items[index].id, row)
    }

    func showReferencesInMountedRows() {
        for row in mountedViews.values where !row.referenceMarkers.isEmpty {
            row.showReferences(references.confirmed)
        }
    }
}

extension TranscriptDocumentView {
    /// Shows referenced lines in their file, where the transcript can show one.
    var openLines: ((LineReference) -> Void)? {
        onInspectFile.map { [weak self] inspect in
            { reference in
                guard let directory = self?.pathLinkBaseDirectories.first else { return }
                inspect(reference.file(in: directory).path, reference.lines.lowerBound, reference.lines.upperBound)
            }
        }
    }

    func diffInspectAction(payload: DiffPayload) -> (() -> Void)? {
        onInspectDiff.map { handler in
            { [weak self] in self?.rowPeek.cancel(); handler(payload.callID, payload.path) }
        }
    }

    func diffOpenFileAction(payload: DiffPayload) -> (() -> Void)? {
        guard !payload.path.isEmpty, let onInspectFile else { return nil }
        return { [weak self] in self?.rowPeek.cancel(); onInspectFile(payload.path, nil, nil) }
    }
}
