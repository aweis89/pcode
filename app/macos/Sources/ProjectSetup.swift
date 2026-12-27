import Foundation

/// Whether a project's git has a commit for sessions to start worktrees from.
enum ProjectRepository: Equatable {
    case ready
    /// `git init` and nothing since. `isEmpty`: no files waiting to be committed either.
    case noCommits(isEmpty: Bool)
    case notGit

    var explanation: String {
        switch self {
        case .ready: return ""
        case .noCommits(isEmpty: true):
            return "Sessions share this folder until the first commit."
        case .noCommits(isEmpty: false):
            return "Sessions share this folder until you commit its files."
        case .notGit:
            return "Sessions share this folder. With git, each can have its own worktree."
        }
    }

    /// Files already here are the user's to commit, so then there is nothing to offer.
    var setupTitle: String? {
        switch self {
        case .ready, .noCommits(isEmpty: false): return nil
        case .noCommits(isEmpty: true): return "Create First Commit"
        case .notGit: return "Set Up Git"
        }
    }

    static func inspect(_ directory: String) -> ProjectRepository {
        let inside = ForkWorkspaceProbe.runGit(["rev-parse", "--is-inside-work-tree"], in: directory)
        // Status 128 is git's own "not a repository"; anything else (no git, no developer
        // tools) says nothing about the folder.
        guard inside.status == 0 else { return inside.status == 128 ? .notGit : .ready }
        guard ForkWorkspaceProbe.runGit(["rev-parse", "--verify", "--quiet", "HEAD"], in: directory).status != 0
        else { return .ready }
        // Fetched but nothing checked out yet: a worktree starts from the remote's branch.
        guard ForkWorkspaceProbe.runGit(["for-each-ref", "--count=1", "refs/remotes"], in: directory).stdout.isEmpty
        else { return .ready }
        // The commit belongs to the whole repository, so a subfolder can't offer it.
        guard ForkWorkspaceProbe.runGit(["rev-parse", "--show-prefix"], in: directory).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .noCommits(isEmpty: false) }
        // As `pcode.project_create` tells an empty project.
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return .noCommits(isEmpty: Set(contents).isSubset(of: [".git", ".DS_Store", ".worktrees"]))
    }
}

extension ComposerSession {
    enum WorktreeChoice: String, CaseIterable {
        case automatic, new, main
    }

    static func isMainCheckout(_ directory: String) -> Bool {
        var current = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        while current.path != "/" {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path,
                                              isDirectory: &isDirectory) {
                return isDirectory.boolValue
            }
            current.deleteLastPathComponent()
        }
        return false
    }

    /// Look again at what git offers here, off the main thread.
    func refreshRepository() {
        guard isUnusedDraft else { return }
        let directory = directory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = ProjectRepository.inspect(directory)
            DispatchQueue.main.async { self?.repositoryFound(found) }
        }
    }
}

/// Creating projects, and git for folders that lack it (`pcode --project-init`).
enum ProjectSetup {
    struct Failure: Error {
        let message: String
    }

    /// Create `path` if needed and set up its git; succeeds with a note, usually empty.
    static func run(_ path: String, completion: @escaping (Result<String, Failure>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = NativeCommands.runPcode(
                ["--project-init", path], directory: NSHomeDirectory(), timeout: 60)
            let outcome = outcome(status: result.status, output: result.output)
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    /// The last line is the answer: a login shell may print above it.
    static func outcome(status: Int32, output: String) -> Result<String, Failure> {
        let last = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        guard status == 0 else {
            return .failure(Failure(message: last.isEmpty ? "Could not set up the project." : last))
        }
        let reply = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any]
        return .success(reply?["note"] as? String ?? "")
    }

    /// Where a project given only a name goes: the `default_projects_dir` setting, else
    /// the folder that holds most of the known projects.
    static func defaultParent(
        projects: [String],
        preferences: [String: Any] = Preferences.load(),
        home: String = Paths.normalize(NSHomeDirectory())
    ) -> String {
        if let set = preferences["default_projects_dir"] as? String, !set.isEmpty {
            return Paths.normalize((set as NSString).expandingTildeInPath)
        }
        var counts: [String: Int] = [:]
        for project in projects where project.hasPrefix(home + "/") && !project.contains("/.") {
            counts[(project as NSString).deletingLastPathComponent, default: 0] += 1
        }
        // Ties go by path, so the answer doesn't change as projects reorder.
        let best = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }
        return best?.key ?? home + "/Projects"
    }

    /// The folder `query` names (a path, or a name under `parent`) when choosing it would
    /// open or create a project the launcher doesn't list already. One of `known` is
    /// returned as it is, however its name was capitalized.
    static func candidate(
        query: String, parent: String, listed: [DirectoryCandidate], known: [DirectoryCandidate] = []
    ) -> DirectoryCandidate? {
        let name: String
        let folder: String
        if PathCompleter.isPathQuery(query) {
            guard let parts = PathCompleter.split(query) else { return nil }
            (folder, name) = (parts.parent, parts.prefix.trimmingCharacters(in: .whitespaces))
            // A missing parent is more likely a typo than a wish for both.
            guard FileManager.default.fileExists(atPath: folder) else { return nil }
        } else {
            (folder, name) = (parent, query.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":") else { return nil }
        var path = Paths.normalize((folder as NSString).appendingPathComponent(name))
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        guard !exists || isDirectory.boolValue else { return nil }
        if exists, let names = try? FileManager.default.contentsOfDirectory(atPath: folder), !names.contains(name),
           let onDisk = names.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            path = Paths.normalize((folder as NSString).appendingPathComponent(onDisk))
        }
        guard !listed.contains(where: { $0.path == path }) else { return nil }
        if let match = known.first(where: { $0.path == path }) { return match }
        return DirectoryCandidate(
            path: path, name: (path as NSString).lastPathComponent, abbreviatedPath: Paths.abbreviate(path), openCount: 0, recentCount: 0,
            isCurrent: false, isPinned: false, isRawPath: true, isNew: !exists)
    }
}
