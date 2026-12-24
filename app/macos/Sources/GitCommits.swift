import Foundation

/// A commit's subject, author and per-file counts.
struct CommitSummary: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let path: String
        /// Nil for a binary file.
        let added: Int?
        let removed: Int?
    }

    let hash: String
    let subject: String
    let author: String
    let date: Date
    let files: [File]

    var added: Int { files.reduce(0) { $0 + ($1.added ?? 0) } }
    var removed: Int { files.reduce(0) { $0 + ($1.removed ?? 0) } }

    /// `git show --numstat --format=%H%x00%s%x00%an%x00%ct%x00`.
    init?(showOutput: String) {
        let fields = showOutput.split(separator: "\0", maxSplits: 4, omittingEmptySubsequences: false)
        guard fields.count == 5, let seconds = TimeInterval(fields[3]) else { return nil }
        hash = String(fields[0])
        subject = String(fields[1])
        author = String(fields[2])
        date = Date(timeIntervalSince1970: seconds)
        files = fields[4].split(separator: "\n").compactMap { line in
            let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { return nil }
            return File(path: String(columns[2]), added: Int(columns[0]), removed: Int(columns[1]))
        }
    }
}

/// Single commits, for the hashes answers mention.
extension GitDiffProvider {
    /// Those of `hashes` (full or abbreviated) that name a commit in `directory`'s repository.
    /// Nil when Git couldn't be asked.
    func existingCommits(_ hashes: [String], in directory: String) async -> Set<String>? {
        let hashes = hashes.filter(CommitLink.isHash)
        guard !hashes.isEmpty, isExistingDirectory(directory) else { return [] }
        // One call for all of them; `--ignore-missing` skips the ones Git doesn't have.
        guard let log = try? await runGit(
            ["log", "--ignore-missing", "--no-walk=unsorted", "--no-show-signature", "--format=%H"] + hashes + ["--"],
            in: directory), log.status == 0 else { return nil }
        let found = log.stdoutString.split(separator: "\n")
        return Set(hashes.filter { hash in found.contains { $0.hasPrefix(hash) } })
    }

    /// What a commit says and touches, or nil when Git doesn't have it.
    func commitSummary(_ hash: String, in directory: String) async -> CommitSummary? {
        guard CommitLink.isHash(hash), isExistingDirectory(directory),
              let show = try? await runGit(
                ["-c", "core.quotepath=false", "show", "--no-show-signature", "--no-color", "--no-ext-diff",
                 "-m", "--first-parent", "--find-renames", "--numstat", "--format=%H%x00%s%x00%an%x00%ct%x00", hash, "--"],
                in: directory), show.status == 0 else { return nil }
        return CommitSummary(showOutput: show.stdoutString)
    }

    /// The changes a commit made, a merge's against its first parent.
    func fetchCommit(_ hash: String, in directory: String) async -> GitDiffResult {
        guard isExistingDirectory(directory), CommitLink.isHash(hash) else { return .notAGitRepo }
        do {
            guard let repoRoot = try await resolveRepoRoot(in: directory) else { return .notAGitRepo }
            let show = try await runGit(
                ["-c", "core.quotepath=false", "show", "--no-show-signature", "--format=", "-m", "--first-parent", "--patch"]
                    + Self.diffOptions + [hash, "--"],
                in: repoRoot)
            guard show.status == 0 else {
                return GitDiffResult(
                    hasGitRepo: true, files: [], baseBranchName: nil,
                    error: trimmedError(show.stderrString, fallback: "git show \(hash) failed"))
            }
            let files = parseGitDiffOutput(show.stdoutString, repoRoot: repoRoot, sessionDirectory: directory)
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                // Lists put the file written last first; when these were says nothing here.
                .map { file in
                    FileDiff(
                        id: file.id, path: file.path, absolutePath: file.absolutePath, kind: file.kind,
                        added: file.added, removed: file.removed, hunks: file.hunks, rawPatch: file.rawPatch,
                        lastModifiedAt: .distantPast, truncated: file.truncated, language: file.language)
                }
            return GitDiffResult(hasGitRepo: true, files: files, baseBranchName: nil, error: nil)
        } catch {
            return GitDiffResult(
                hasGitRepo: true, files: [], baseBranchName: nil, error: error.localizedDescription)
        }
    }
}
