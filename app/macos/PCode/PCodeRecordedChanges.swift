import Foundation

/// What pcode read from Git about a session's own worktree (`session_changes.py`), kept in the
/// session's directory. It has the files shell commands changed, which no edit event reports,
/// and outlives both the merge and the worktree. A session in a shared checkout has none.
struct PCodeRecordedChanges: Decodable, Equatable, Hashable, Sendable {
    struct File: Decodable, Equatable, Hashable, Sendable {
        let path: String
        /// What it was called before the session renamed it.
        let names: [String]
        let kind: String
        let added: Int
        let removed: Int
    }

    let version: Int
    /// The worktree, and the main checkout of its repository.
    private(set) var root: String
    private(set) var main: String
    let base: String
    /// The commit checked out, empty when the session's commits aren't all in it.
    let head: String
    let uncommitted: Bool
    let merged: Bool
    let pushed: Bool?
    /// The session's commits not yet seen in `base`, and on its remote where it has one.
    let unlanded: [String]
    let files: [File]
    /// The session's own commits, oldest first.
    let commits: [String]?

    /// When this was saved. An edit after it isn't counted here yet.
    private(set) var savedAt = Date.distantPast
    /// Whether the worktree was there when this was read.
    private(set) var hasWorktree = true

    private enum CodingKeys: String, CodingKey {
        case version, root, main, base, head, uncommitted, merged, pushed, unlanded, files, commits
    }

    static func load(sessionID: String, sessions: URL = PCodeSessionInfo.root) -> Self? {
        guard PCode.valid(sessionID, length: 1...64) else { return nil }
        let file = sessions.appendingPathComponent(sessionID, isDirectory: true).appendingPathComponent("changes.json")
        guard let data = try? Data(contentsOf: file),
              var recorded = try? JSONDecoder().decode(Self.self, from: data), recorded.version == 1 else { return nil }
        recorded.root = recorded.root.withoutPrivatePrefix
        recorded.main = recorded.main.withoutPrivatePrefix
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        recorded.savedAt = attributes?[.modificationDate] as? Date ?? .distantPast
        recorded.hasWorktree = FileManager.default.fileExists(atPath: recorded.root)
        return recorded
    }

    /// The recorded files, then the edits made outside the worktree. Inside it Git's answer
    /// replaces the edit tools', except that a file edited since the last look during a turn
    /// is shown at once.
    func files(with edits: [PCodeFileDiff], in directory: String, isRunning: Bool) -> [PCodeFileDiff] {
        diffs + unrecorded(edits, in: directory, isRunning: isRunning)
    }

    /// The `edits` that `files` doesn't stand for.
    func unrecorded(_ edits: [PCodeFileDiff], in directory: String, isRunning: Bool) -> [PCodeFileDiff] {
        let known = knownNames
        return edits.filter { edit in
            let path = edit.resolvedPath(in: directory)
            if path.hasPrefix(root + "/") {
                return isRunning && !known.contains(String(path.dropFirst(root.count + 1)))
            }
            return !isMoved(path, known: known)
        }
    }

    /// Edits of recorded files that resolve to the main checkout: with the worktree gone the
    /// session moved there, its earlier edits with it. An edit made there since looks the
    /// same, so Git is asked whether these files have uncommitted changes.
    func movedPaths(_ edits: [PCodeFileDiff], in directory: String) -> [String] {
        let known = knownNames
        return edits.map { $0.resolvedPath(in: directory) }.filter { isMoved($0, known: known) }
    }

    private var knownNames: Set<String> { Set(files.flatMap { [$0.path] + $0.names }) }

    private func isMoved(_ path: String, known: Set<String>) -> Bool {
        !hasWorktree && path.hasPrefix(main + "/") && known.contains(String(path.dropFirst(main.count + 1)))
    }

    /// Open from the main checkout once the worktree is gone.
    var diffs: [PCodeFileDiff] {
        files.map { file in
            PCodeFileDiff(
                id: "recorded:\(file.path)", path: file.path,
                absolutePath: (hasWorktree ? root : main) + "/" + file.path,
                kind: PCodeFileChangeKind(rawValue: file.kind) ?? .modified,
                added: file.added, removed: file.removed, lastModifiedAt: .distantPast)
        }
    }

    /// The files Git can still be asked about where they were changed.
    static func checkedPaths(_ files: [PCodeFileDiff], recorded: Self?, in directory: String) -> [String] {
        let gone = recorded.map { !$0.hasWorktree } ?? false
        return files.filter { !gone || !$0.id.hasPrefix("recorded:") }.map { $0.resolvedPath(in: directory) }
    }
}

extension PCodeFileDiff {
    func resolvedPath(in directory: String) -> String {
        let path = absolutePath
            ?? (path.hasPrefix("/") ? path : (directory as NSString).appendingPathComponent(path))
        return path.withoutPrivatePrefix
    }
}

private extension String {
    /// `/tmp/x` for `/private/tmp/x`: Git and Python name the second, Foundation the first, but
    /// only for a file that exists.
    var withoutPrivatePrefix: String {
        for name in ["/tmp/", "/var/"] where hasPrefix("/private" + name) {
            return String(dropFirst("/private".count))
        }
        return self
    }
}
