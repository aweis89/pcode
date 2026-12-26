import Combine
import Foundation

/// The first line of a composer's draft (`BlankPane.draftTitle`), nil without one.
final class ComposerDraftTitle: ObservableObject {
    @Published var title: String?
}

/// The leading `/word` of a composer's command draft, nil otherwise.
final class ComposerDraftCommand: ObservableObject {
    @Published var word: String?
}

/// A brand-new native session pane that nothing has been sent from yet: the
/// empty-pane block shows in it (`EmptyPaneView`), and the sidebar lists it
/// as a draft rather than a session. Pure rules, so they can be tested apart from
/// the pane (`SessionPane.isBlank` applies them).
enum BlankPane {
    /// What `isBlank` looks at, read off the pane and its composer.
    struct Inputs: Equatable {
        /// Opened as a new session: not resuming one, and no restored host with a session.
        var openedAsNew = true
        var hasSessionID = false
        /// The user sent something: a prompt, a `!command`, or a command queued before
        /// the host attached (`ComposerSession.hasSentInput`).
        var hasSentInput = false
        /// Messages waiting: the composer's unsent outbox and the host's queue.
        var queuedCount = 0
        /// A turn is running (`busy`, or `prompt_state` "running").
        var turnRunning = false
        /// The transcript shows nothing (no rows, not even a stand-in prompt).
        var transcriptEmpty = true
    }

    /// Whether the pane is blank now. Sticky: once it isn't (`wasBlank` false), it
    /// never is again, even while the host has yet to report the session id.
    static func isBlank(_ inputs: Inputs, wasBlank: Bool = true) -> Bool {
        wasBlank
            && inputs.openedAsNew
            && !inputs.hasSessionID
            && !inputs.hasSentInput
            && inputs.queuedCount == 0
            && !inputs.turnRunning
            && inputs.transcriptEmpty
    }

    /// Whether the composer holds a draft: any non-whitespace text (a pasted image is
    /// named in the text as its path).
    static func hasDraft(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The draft's first non-empty line, trimmed: what a draft row is titled with.
    static func draftTitle(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// The sidebar title of a blank pane's row.
    static func rowTitle(draftTitle: String?) -> String {
        guard let draftTitle, !draftTitle.isEmpty else { return "New session" }
        return draftTitle
    }

    /// Whether leaving a pane (selection moving elsewhere) should close it quietly:
    /// a blank pane with no draft and no live bottom shell, unless the app is quitting to restart.
    static func shouldDiscardOnDeselect(
        isBlank: Bool, hasDraft: Bool, hasShell: Bool = false, restarting: Bool
    ) -> Bool {
        isBlank && !hasDraft && !hasShell && !restarting
    }

    /// One open pane, as `reusableIndex` sees it.
    struct Candidate: Equatable {
        var directory: String
        var isBlank: Bool
        var hasDraft = false
    }

    /// The pane a new session in `directory` should reuse: the first blank one opened
    /// in that same directory (paths compared normalized), if any. When `allowDraft` is
    /// false (e.g. `/new PROMPT`), a blank pane holding an unsent draft is left alone.
    static func reusableIndex(in candidates: [Candidate], directory: String, allowDraft: Bool = true) -> Int? {
        let target = Paths.normalize(directory)
        return candidates.firstIndex {
            $0.isBlank && (allowDraft || !$0.hasDraft) && Paths.normalize($0.directory) == target
        }
    }

    /// How many recent sessions the empty-pane block lists.
    static let recentLimit = 4

    /// Saved sessions in `project` that aren't open here, newest first, at most `limit`.
    /// Unused sessions (no activity) are left out.
    static func recentSessions(
        _ history: [SessionInfo], project: String, openIDs: Set<String>, limit: Int = recentLimit
    ) -> [SessionInfo] {
        let project = Paths.normalize(project)
        let matching = history.filter {
            $0.normalizedProjectPath == project && !openIDs.contains($0.id) && $0.hasActivity
        }
        let sorted = matching.enumerated().sorted { lhs, rhs in
            let lhsDate = lhs.element.updatedDate ?? .distantPast
            let rhsDate = rhs.element.updatedDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.offset < rhs.offset
        }
        return Array(sorted.prefix(max(0, limit)).map(\.element))
    }

    /// The muted text beside the project name: the branch and the worktree, once
    /// when they are the same name, or nil with neither.
    static func identityDetail(branch: String?, worktree: String?) -> String? {
        let parts = [branch, worktree].compactMap { $0?.isEmpty == false ? $0 : nil }
        guard let first = parts.first else { return nil }
        if parts.count == 2, parts[1] != first { return "\(first) · \(parts[1])" }
        return first
    }
}

/// The checked-out branch of a directory, read from `.git/HEAD` (a few small file
/// reads, no `git` process), following a worktree's or submodule's `.git` file.
enum GitHead {
    /// The branch `HEAD` names (`ref: refs/heads/<branch>`), or a detached HEAD's short
    /// commit; nil for anything else.
    static func branch(fromHEAD contents: String) -> String? {
        let text = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("ref:") {
            let ref = text.dropFirst(4).trimmingCharacters(in: .whitespaces)
            let prefix = "refs/heads/"
            guard ref.hasPrefix(prefix) else { return ref.isEmpty ? nil : ref }
            let name = String(ref.dropFirst(prefix.count))
            return name.isEmpty ? nil : name
        }
        let hexDigits = CharacterSet(charactersIn: "0123456789abcdef")
        guard text.count >= 7, text.unicodeScalars.allSatisfy(hexDigits.contains) else { return nil }
        return String(text.prefix(7))
    }

    /// The git directory a `.git` file points at (`gitdir: <path>`), resolved
    /// against `base`, the directory holding that file.
    static func gitDir(fromDotGitFile contents: String, base: String) -> String? {
        let text = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("gitdir:") else { return nil }
        let path = text.dropFirst(7).trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        if path.hasPrefix("/") { return Paths.normalize(path) }
        return Paths.normalize((base as NSString).appendingPathComponent(path))
    }

    /// The top of the checkout `directory` is in; nil outside one.
    static func root(of directory: String, fileManager: FileManager = .default) -> String? {
        var current = Paths.normalize(directory)
        while !fileManager.fileExists(atPath: (current as NSString).appendingPathComponent(".git")) {
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { return nil }
            current = parent
        }
        return current
    }

    /// The branch checked out in `directory` or the nearest enclosing repository;
    /// nil outside one.
    static func branch(in directory: String, fileManager: FileManager = .default) -> String? {
        var current = Paths.normalize(directory)
        while true {
            let dotGit = (current as NSString).appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: dotGit, isDirectory: &isDir) {
                let resolved: String?
                if isDir.boolValue {
                    resolved = dotGit
                } else {
                    let base = current
                    resolved = (try? String(contentsOfFile: dotGit, encoding: .utf8))
                        .flatMap { Self.gitDir(fromDotGitFile: $0, base: base) }
                }
                guard let resolved,
                      let head = try? String(contentsOfFile: (resolved as NSString).appendingPathComponent("HEAD"), encoding: .utf8)
                else { return nil }
                return branch(fromHEAD: head)
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { return nil }
            current = parent
        }
    }
}
