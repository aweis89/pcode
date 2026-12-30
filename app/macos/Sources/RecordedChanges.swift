import Foundation

/// What pcode read from Git about one worktree of a session (`session_changes.py`). It has the
/// files shell commands changed, which no edit event reports, and outlives both the merge and
/// the worktree.
struct RecordedWorktree: Decodable, Equatable, Hashable, Sendable {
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
    fileprivate(set) var root: String
    fileprivate(set) var main: String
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
    /// Set for a worktree the session made with a command of its own: whether that is gone. Its
    /// path can be another worktree's by now.
    let gone: Bool?

    /// Whether the worktree was there when this was read.
    fileprivate(set) var hasWorktree = true
    /// Made by the session, not the one it runs in.
    var isMade: Bool { gone != nil }

    private enum CodingKeys: String, CodingKey {
        case version, root, main, base, head, uncommitted, merged, pushed, unlanded, files, commits, gone
    }

    /// Where its files are now. What is left of a removed one is in the main checkout.
    var place: String { hasWorktree ? root : main }

    fileprivate var knownNames: Set<String> { Set(files.flatMap { [$0.path] + $0.names }) }
}

/// The records of a session's worktrees, kept in its directory: the one it runs in, then those
/// it made itself. A session that only ever worked in a shared checkout has none.
struct RecordedChanges: Decodable, Equatable, Hashable, Sendable {
    private(set) var worktrees: [RecordedWorktree]
    /// When this was saved. An edit after it isn't counted here yet.
    private(set) var savedAt = Date.distantPast

    private enum CodingKeys: String, CodingKey { case root, worktrees }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        worktrees = values.contains(.root) ? [try RecordedWorktree(from: decoder)] : []
        worktrees += try values.decodeIfPresent([RecordedWorktree].self, forKey: .worktrees) ?? []
        for index in worktrees.indices {
            worktrees[index].root = worktrees[index].root.withoutPrivatePrefix
            worktrees[index].main = worktrees[index].main.withoutPrivatePrefix
            worktrees[index].hasWorktree = worktrees[index].gone != true
        }
    }

    static func load(sessionID: String, sessions: URL = SessionInfo.root) -> Self? {
        guard PCode.valid(sessionID, length: 1...64) else { return nil }
        let file = sessions.appendingPathComponent(sessionID, isDirectory: true).appendingPathComponent("changes.json")
        guard let data = try? Data(contentsOf: file),
              var recorded = try? JSONDecoder().decode(Self.self, from: data),
              !recorded.worktrees.isEmpty, recorded.worktrees.allSatisfy({ $0.version == 1 }) else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        recorded.savedAt = attributes?[.modificationDate] as? Date ?? .distantPast
        for index in recorded.worktrees.indices where recorded.worktrees[index].hasWorktree {
            recorded.worktrees[index].hasWorktree = FileManager.default.fileExists(
                atPath: recorded.worktrees[index].root)
        }
        return recorded
    }

    /// The worktree the session runs, or ran, in.
    private var own: RecordedWorktree? { worktrees.first { !$0.isMade } }

    /// The main checkout of its repository, else of the first one it made.
    var main: String { (own ?? worktrees.first)?.main ?? "" }

    var hasCommits: Bool { worktrees.contains { $0.commits?.isEmpty == false } }

    /// The recorded files, then the edits made outside these worktrees. Inside them Git's answer
    /// replaces the edit tools', except that a file edited since the last look during a turn
    /// is shown at once.
    func files(with edits: [FileDiff], in directory: String, isRunning: Bool) -> [FileDiff] {
        diffs + unrecorded(edits, in: directory, isRunning: isRunning)
    }

    /// The `edits` that `files` doesn't stand for.
    func unrecorded(_ edits: [FileDiff], in directory: String, isRunning: Bool) -> [FileDiff] {
        let known = worktrees.map { (worktree: $0, names: $0.knownNames) }
        return edits.filter { edit in
            let path = edit.resolvedPath(in: directory)
            // The latest one made there, where a path was used again.
            if let (worktree, names) = known.last(where: { path.hasPrefix($0.worktree.root + "/") }) {
                return isRunning && worktree.gone != true
                    && !names.contains(String(path.dropFirst(worktree.root.count + 1)))
            }
            return !isMoved(path)
        }
    }

    /// Edits of recorded files that resolve to the main checkout: with its own worktree gone the
    /// session moved there, its earlier edits with it. An edit made there since looks the
    /// same, so Git is asked whether these files have uncommitted changes.
    func movedPaths(_ edits: [FileDiff], in directory: String) -> [String] {
        edits.map { $0.resolvedPath(in: directory) }.filter(isMoved)
    }

    private func isMoved(_ path: String) -> Bool {
        guard let own, !own.hasWorktree, path.hasPrefix(own.main + "/") else { return false }
        return own.knownNames.contains(String(path.dropFirst(own.main.count + 1)))
    }

    /// A changed file where it is now, with all that was done to it in worktrees that are gone.
    struct Row {
        /// Its path in the repository.
        let path: String
        let absolutePath: String
        fileprivate(set) var kind: FileChangeKind
        fileprivate(set) var added: Int
        fileprivate(set) var removed: Int
    }

    var rows: [Row] {
        var rows: [Row] = []
        var known: [String: Int] = [:]
        for worktree in worktrees {
            for file in worktree.files {
                let absolutePath = worktree.place + "/" + file.path
                let kind = FileChangeKind(rawValue: file.kind) ?? .modified
                guard let index = known[absolutePath] else {
                    known[absolutePath] = rows.count
                    rows.append(Row(
                        path: file.path, absolutePath: absolutePath, kind: kind, added: file.added, removed: file.removed))
                    continue
                }
                rows[index].added += file.added
                rows[index].removed += file.removed
                // Still new, however often it was edited since.
                if rows[index].kind != .added || kind == .deleted { rows[index].kind = kind }
            }
        }
        return rows
    }

    var diffs: [FileDiff] {
        rows.map { row in
            FileDiff(
                id: Self.idPrefix + row.absolutePath, path: row.path, absolutePath: row.absolutePath,
                kind: row.kind, added: row.added, removed: row.removed, lastModifiedAt: .distantPast)
        }
    }

    static let idPrefix = "recorded:"

    /// The files Git can still be asked about where they were changed.
    static func checkedPaths(_ files: [FileDiff], recorded: Self?, in directory: String) -> [String] {
        let asked = recorded?.own?.hasWorktree == true ? recorded?.own : nil
        return files.filter { file in
            guard file.id.hasPrefix(idPrefix) else { return true }
            return asked.map { file.resolvedPath(in: directory).hasPrefix($0.root + "/") } ?? false
        }
        .map { $0.resolvedPath(in: directory) }
    }

    /// The worktrees whose files `checkedPaths` leaves out, or can't speak for: gone, made by the
    /// session, or with another branch checked out.
    var toAsk: Self? {
        var asked = self
        asked.worktrees = worktrees.filter {
            !$0.files.isEmpty && ($0.isMade || !$0.hasWorktree || $0.head.isEmpty)
        }
        return asked.worktrees.isEmpty ? nil : asked
    }
}

extension GitDiffProvider {
    /// The patches behind a session's recorded changes, by where the file is now: its own
    /// commits oldest first, then what is uncommitted in its worktree. They are there after a
    /// merge, when nothing differs from the base branch any more, and after the worktree is
    /// gone. Added up per file as `session_changes.py` counts them, less any commit Git has since
    /// thrown away. Files of a worktree Git can't speak for are left out; nil when that is all.
    func recordedPatches(of recorded: RecordedChanges) async -> [String: FileDiff]? {
        var files: [String: FileDiff] = [:]
        var unread: Set<String> = []
        for worktree in recorded.worktrees where !worktree.files.isEmpty {
            guard let patches = await patches(of: worktree) else {
                unread.formUnion(worktree.files.map { worktree.place + "/" + $0.path })
                continue
            }
            for (path, diff) in patches {
                let place = worktree.place + "/" + path
                files[place] = files[place].map { mergeFileDiffs($0, diff) } ?? diff
            }
        }
        guard !Task.isCancelled, unread.isEmpty || !files.isEmpty else { return nil }
        return files.filter { !unread.contains($0.key) }
    }

    /// Why a session's changes aren't finished, or nil when they are merged or nothing is left to
    /// tell by. Where Git fails, the record's word stands. `unfinished` in
    /// `src/pcode/mobile_changes.py` says the same for phones.
    func unfinished(_ recorded: RecordedChanges) async -> String? {
        var furthest: MergeState?
        for worktree in recorded.worktrees
        where !worktree.files.isEmpty && (worktree.uncommitted || !worktree.merged) {
            // What there was to finish is gone.
            guard worktree.hasWorktree || !worktree.uncommitted,
                  FileManager.default.fileExists(atPath: worktree.main) else { continue }
            var state = await mergeState(of: worktree)
            if state == nil, await !isSettled(worktree) {
                state = worktree.uncommitted ? .uncommitted(base: worktree.base) : .unmerged(base: worktree.base)
            }
            if let state, state.distanceFromMerged > furthest?.distanceFromMerged ?? -1 { furthest = state }
        }
        switch furthest {
        case .uncommitted: return "Has uncommitted changes"
        case .unmerged(let base) where !base.isEmpty: return "Not merged into \(base)"
        case .unmerged, .merged, nil: return nil
        }
    }

    /// Whether nothing is left to merge though `mergeState` can't tell: Git tracks none of the
    /// files any more, such as new ones that were deleted, or the user committed them there.
    private func isSettled(_ recorded: RecordedWorktree) async -> Bool {
        guard recorded.hasWorktree else { return false }
        do {
            guard try await resolveRepoRoot(in: recorded.root) != nil else { return false }
            let state = try await askMergeState(
                in: recorded.root, absolutePaths: recorded.files.map { recorded.root + "/" + $0.path },
                base: recorded.base.isEmpty ? nil : recorded.base, pullRequestMerged: false)
            // With commits of its own not seen in the base, what is checked out says too little.
            if case .merged = state { return recorded.unlanded.isEmpty }
            return state == nil
        } catch {
            return false
        }
    }

    /// Where the changes in all of these worktrees stand: the one furthest from merged.
    func mergeState(of recorded: RecordedChanges) async -> MergeState? {
        var states: [MergeState] = []
        var isKnown = true
        for worktree in recorded.worktrees where !worktree.files.isEmpty {
            if let state = await mergeState(of: worktree) { states.append(state) } else { isKnown = false }
        }
        let state = states.max { $0.distanceFromMerged < $1.distanceFromMerged }
        // The rest being merged says nothing of the one Git can't speak for.
        if case .merged = state, !isKnown { return nil }
        return state
    }
}

extension FileDiff {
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
