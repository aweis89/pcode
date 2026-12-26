import Foundation
import Testing

@testable import Pcode

@MainActor
struct RecordedChangesTests {
    private func recorded(root: URL, main: URL, head: String = "", unlanded: [String] = [], uncommitted: Bool = false, merged: Bool = false)
        throws -> RecordedChanges {
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-recorded-\(UUID().uuidString)")
        let session = sessions.appendingPathComponent("s1")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sessions) }
        let json: [String: Any] = [
            "version": 1, "root": root.path, "main": main.path, "branch": "topic", "base": "master", "head": head,
            "uncommitted": uncommitted, "merged": merged, "pushed": NSNull(), "unlanded": unlanded,
            "files": [["path": "src/a.py", "names": ["src/old.py"], "kind": "added", "added": 7, "removed": 2]],
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: session.appendingPathComponent("changes.json"))
        return try #require(RecordedChanges.load(sessionID: "s1", sessions: sessions))
    }

    @Test func gitsFilesReplaceTheEditToolsInsideTheWorktree() throws {
        let main = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-main-\(UUID().uuidString)")
        let root = main.appendingPathComponent(".worktrees/s1")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: main) }
        let edits = [
            FileDiff(path: "src/a.py", added: 1),
            FileDiff(path: "src/new.py", added: 1),
            FileDiff(path: "/elsewhere/b.py", absolutePath: "/elsewhere/b.py", added: 3),
        ]
        let here = try recorded(root: root, main: main)
        #expect(here.files(with: edits, in: root.path, isRunning: false).map(\.path) == ["src/a.py", "/elsewhere/b.py"])
        #expect(
            here.files(with: edits, in: root.path, isRunning: true).map(\.path)
                == ["src/a.py", "src/new.py", "/elsewhere/b.py"])
        #expect(here.files(with: [], in: root.path, isRunning: false).map(\.added) == [7])

        // Its worktree removed, the session carries on in the main checkout.
        try FileManager.default.removeItem(at: root)
        let gone = try recorded(root: root, main: main)
        let files = gone.files(with: [edits[0], FileDiff(path: "src/old.py", added: 9), edits[2]], in: main.path, isRunning: false)
        #expect(files.map(\.added) == [7, 3])
        #expect(files[0].absolutePath == main.path + "/src/a.py")
        #expect(RecordedChanges.checkedPaths(files, recorded: gone, in: main.path) == ["/elsewhere/b.py"])
        #expect(gone.movedPaths(edits, in: main.path) == [main.path + "/src/a.py"])
        #expect(here.movedPaths(edits, in: root.path).isEmpty)
        let glance = WorkGlance(
            work: SessionResults.build(
                tree: ConversationTree(), changes: gone.diffs, mergeState: .merged(base: "master", pushed: true)).work)
        #expect(glance?.lines == .init(files: 1, added: 7, removed: 2))
        #expect(glance?.status?.text == "Merged")
    }

    @Test func aRemovedWorktreesChangesFollowTheirCommitIntoTheBranch() async throws {
        let main = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("pcode-landed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: main.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: main) }
        @discardableResult func git(_ arguments: String...) throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-c", "user.email=test@example.com", "-c", "user.name=Test"] + arguments
            process.currentDirectoryURL = main
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ name: String) throws {
            try "x\n".write(to: main.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try git("add", ".")
            try git("commit", "-q", "-m", name)
        }
        try git("init", "-q", "-b", "master")
        try commit("first.txt")
        try git("update-ref", "refs/remotes/origin/master", "HEAD")
        try git("checkout", "-q", "-b", "topic")
        try commit("src/a.py")
        let head = try git("rev-parse", "HEAD")
        try git("checkout", "-q", "master")

        let gone = main.appendingPathComponent(".worktrees/s1")
        let provider = GitDiffProvider()
        func state(head: String = head, commit: String? = nil, uncommitted: Bool = false, merged: Bool = false) async throws -> MergeState? {
            await provider.mergeState(
                of: try recorded(root: gone, main: main, head: head, unlanded: [commit ?? head], uncommitted: uncommitted, merged: merged))
        }
        #expect(try await state() == .unmerged(base: "master"))
        // Its worktree had another branch out, which the mainline has.
        #expect(try await state(head: "", commit: head) == .unmerged(base: "master"))
        // pcode saw it land, as a squash merge whose file has changed since.
        #expect(try await state(merged: true) == .merged(base: "master", pushed: nil))
        try git("merge", "-q", "--ff-only", "topic")
        #expect(try await state() == .merged(base: "master", pushed: false))
        try git("update-ref", "refs/remotes/origin/master", "master")
        #expect(try await state() == .merged(base: "master", pushed: true))
        #expect(try await state(uncommitted: true) == nil)
        let lost = String(repeating: "a", count: 40)
        #expect(try await state(head: lost) == nil)
        #expect(try await state(head: lost, merged: true) == .merged(base: "master", pushed: nil))
    }

    private struct Repo {
        let url: URL

        init(branch: String) throws {
            url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("pcode-changes-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try git("init", "-q", "-b", branch)
        }

        @discardableResult func git(_ arguments: String...) throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-c", "user.email=test@example.com", "-c", "user.name=Test"] + arguments
            process.currentDirectoryURL = url
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func write(_ name: String, _ text: String) throws {
            try text.write(to: url.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        @discardableResult func commit(_ name: String, _ text: String) throws -> String {
            try write(name, text)
            try git("add", "-A")
            try git("commit", "-q", "-m", name)
            return try git("rev-parse", "HEAD")
        }
    }

    @MainActor @Test func aMergeMadeElsewhereShowsDuringTheTurnAndTheNextEditTakesItAway() async throws {
        let repo = try Repo(branch: "master")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        try repo.commit("a.txt", "a\n")
        try repo.git("checkout", "-q", "-b", "topic")
        try repo.commit("mine.txt", "mine\n")
        func check(hasCommits: Bool = true, edit: Double = 1) -> WorkWatch.MergeCheck {
            WorkWatch.MergeCheck(
                directory: repo.url.path, paths: [repo.url.path + "/mine.txt"], base: nil, pullRequestMerged: false,
                isRunning: true, lastEdit: Date(timeIntervalSince1970: edit), hasCommits: hasCommits)
        }
        let watch = WorkWatch()
        let following = Task { await watch.followMergeState(check()) }
        try await Task.sleep(for: .seconds(2))
        #expect(watch.mergeState == nil)  // Not merged, which a running turn doesn't say.

        try repo.git("branch", "-f", "master", "topic")
        // Well before the minute after which it would look anyway.
        let deadline = Date().addingTimeInterval(25)
        while watch.mergeState == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        #expect(watch.mergeState == .merged(base: "master", pushed: nil))
        following.cancel()
        await following.value

        try repo.write("mine.txt", "again\n")
        let edited = Task { await watch.followMergeState(check(edit: 2)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(watch.mergeState == nil)
        #expect(watch.hasNewEdits)
        edited.cancel()
        await edited.value

        // Edited and put back: in master, but nothing was merged.
        try repo.git("checkout", "-q", "mine.txt")
        await watch.followMergeState(check(hasCommits: false, edit: 3))
        #expect(watch.mergeState == nil)
    }

    @MainActor @Test func aMergedPullRequestSaysNothingOfALaterCommit() async throws {
        let repo = try Repo(branch: "master")
        let tree = repo.url.path + "-tree"
        defer {
            try? FileManager.default.removeItem(at: repo.url)
            try? FileManager.default.removeItem(atPath: tree)
        }
        try repo.commit("a.txt", "a\n")
        try repo.git("worktree", "add", "-q", "-b", "topic", tree)
        try "mine\n".write(toFile: tree + "/mine.txt", atomically: true, encoding: .utf8)
        try repo.git("-C", tree, "add", "-A")
        try repo.git("-C", tree, "commit", "-q", "-m", "mine")
        func state(mergedAt head: String) async throws -> MergeState? {
            let watch = WorkWatch()
            let following = Task {
                await watch.followMergeState(WorkWatch.MergeCheck(
                    directory: tree, paths: [tree + "/mine.txt"], base: "master", pullRequestMerged: true,
                    isRunning: false, pullRequestHead: head))
            }
            let deadline = Date().addingTimeInterval(20)
            while watch.mergeState == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            following.cancel()
            await following.value
            return watch.mergeState
        }
        let head = try repo.git("-C", tree, "rev-parse", "HEAD")
        #expect(try await state(mergedAt: head) == .merged(base: "master", pushed: nil))
        #expect(try await state(mergedAt: "an earlier one") == .unmerged(base: "master"))
    }

    @MainActor @Test func onlyFinishedWorkIsSaidDuringATurn() {
        for state in [MergeState.uncommitted(base: "m"), .unmerged(base: "m"), .merged(base: "m", pushed: false)] {
            #expect(WorkWatch.shown(state, isRunning: true) == nil)
            #expect(WorkWatch.shown(state, isRunning: false) == state)
        }
        #expect(WorkWatch.shown(.merged(base: "m", pushed: true), isRunning: true) != nil)
    }

    @MainActor @Test func onlyTheSessionsBranchesStartACheck() {
        let old = ["refs/heads/m": "1", "refs/heads/topic": "1", "refs/heads/other": "1"]
        func moved(_ ref: String) -> Bool {
            WorkWatch.moved(
                from: old, to: old.merging([ref: "2"]) { $1 }, base: "m", branch: "refs/heads/topic")
        }
        #expect(moved("refs/heads/m") && moved("refs/remotes/origin/m") && moved("refs/heads/topic"))
        #expect(!moved("refs/heads/other"))
    }

    @MainActor @Test func oneWatcherChecksAPaneAtATime() {
        let watch = WorkWatch(), title = UUID(), peek = UUID()
        watch.lead(title)
        watch.lead(peek)
        watch.stopLeading(peek)
        #expect(watch.leader == title)
        watch.stopLeading(title)
        watch.lead(peek)
        #expect(watch.leader == peek)
    }

    private func record(in repo: Repo, commits: [String], files: [[String: Any]]) throws -> RecordedChanges {
        let json: [String: Any] = [
            "version": 1, "root": repo.url.path, "main": repo.url.path, "base": "master", "head": "",
            "uncommitted": true, "merged": true, "pushed": NSNull(), "unlanded": [String](),
            "commits": commits, "files": files,
        ]
        return try JSONDecoder().decode(RecordedChanges.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func theSessionListHasShellEditsAndMergedWork() async throws {
        let repo = try Repo(branch: "master")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        try repo.commit("old.txt", "one\ntwo\nthree\nfour\n")
        try repo.git("checkout", "-q", "-b", "topic")
        let first = try repo.commit("old.txt", "one\nTWO\nthree\nfour\n")
        try repo.git("mv", "old.txt", "new.txt")
        let second = try repo.commit("new.txt", "one\nTWO\nthree\nFOUR\n")
        // Merged, with someone else's commit on top.
        try repo.git("checkout", "-q", "master")
        try repo.git("merge", "-q", "--ff-only", "topic")
        try repo.commit("theirs.txt", "theirs\n")
        try repo.git("checkout", "-q", "topic")
        try repo.git("merge", "-q", "--ff-only", "master")
        try repo.write("new.txt", "one\nTWO\nTHREE\nFOUR\n")
        try repo.write("made.txt", "made\n")

        // The first is one Git has thrown away.
        let lost = String(repeating: "a", count: 40)
        let recorded = try record(in: repo, commits: [lost, first, second], files: [
            ["path": "new.txt", "names": ["old.txt"], "kind": "renamed", "added": 3, "removed": 3],
            ["path": "made.txt", "names": [String](), "kind": "added", "added": 1, "removed": 0],
        ])
        let store = SessionChangesStore(sessionDirectory: repo.url.path)
        store.setRecordedChanges(recorded, isRunning: false)
        // Counted as the title counts them before any patch is read.
        #expect(store.files(for: .session).map(\.path) == ["new.txt", "made.txt"])
        await store.loadRecordedPatches()
        let files = store.files(for: .session)
        #expect(files.map(\.path) == ["new.txt", "made.txt"])
        #expect(files.map(\.added) == [3, 1])
        #expect(files.map(\.removed) == [3, 0])
        // Three patches in one file, each hunk under an ID of its own.
        #expect(files[0].hunks.count == 3)
        #expect(Set(files[0].hunks.map(\.id)).count == 3)
        #expect(files[0].hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text) == ["TWO", "FOUR", "THREE"])
        #expect(store.totalStats().added == 4)

        // The branch has only what isn't in master yet.
        await store.refreshGit(for: .branch)
        #expect(store.files(for: .branch).map(\.path) == ["made.txt", "new.txt"])
        #expect(store.totalStats(for: .branch).added == 2)
    }

    @Test func anEditNewerThanTheRecordShowsWhileTheTurnRuns() async throws {
        let repo = try Repo(branch: "master")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        try repo.commit("a.txt", "one\n")
        try repo.write("a.txt", "two\n")
        let store = SessionChangesStore(sessionDirectory: repo.url.path, recordSettleNanoseconds: 50_000_000)
        store.setRecordedChanges(
            try record(in: repo, commits: [], files: [
                ["path": "a.txt", "names": [String](), "kind": "modified", "added": 1, "removed": 1]
            ]), isRunning: true)
        await store.loadRecordedPatches()
        #expect(store.files(for: .session).map(\.added) == [1])
        let edit = HostEvent.editCompleted(
            callID: "c1", parentCallID: "", path: "a.txt", operation: "edit",
            patch: "@@ -1 +1,2 @@\n-two\n+three\n+four", added: 2, removed: 1, truncated: false)
        // Replayed on opening the session, it is one the record has already.
        store.apply(.history([edit]))
        #expect(store.files(for: .session).map(\.added) == [1])
        store.apply(edit)
        #expect(store.files(for: .session).map(\.added) == [2])
        // The turn's record is still being saved as it ends.
        store.setRecordedChanges(store.recorded, isRunning: false)
        #expect(store.files(for: .session).map(\.added) == [2])
        for _ in 0..<100 where store.files(for: .session).map(\.added) != [1] {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.files(for: .session).map(\.added) == [1])
    }

    private func made(
        _ name: String, in repo: Repo, gone: Bool, commits: [String] = [], uncommitted: Bool = false, files: [[String: Any]]
    ) -> [String: Any] {
        [
            "version": 1, "root": repo.url.path + "/.worktrees/" + name, "main": repo.url.path, "base": "master",
            "head": commits.last ?? "", "uncommitted": uncommitted, "merged": false, "pushed": NSNull(),
            "unlanded": commits, "commits": commits, "files": files, "gone": gone, "admin": "/x", "made": 1,
        ]
    }

    private func decoded(_ worktrees: [[String: Any]]) throws -> RecordedChanges {
        try JSONDecoder().decode(
            RecordedChanges.self, from: JSONSerialization.data(withJSONObject: ["version": 1, "worktrees": worktrees]))
    }

    /// A session in the main checkout that made its worktrees itself, and removed them.
    @Test func worktreesTheSessionMadeAndRemovedStillCount() async throws {
        let repo = try Repo(branch: "master")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        try repo.commit("a.txt", "one\n")
        try repo.git("checkout", "-q", "-b", "first")
        let first = try repo.commit("a.txt", "one\ntwo\n")
        try repo.git("checkout", "-q", "-b", "second")
        let second = try repo.commit("a.txt", "one\ntwo\nthree\n")
        try repo.git("checkout", "-q", "master")
        try repo.git("merge", "-q", "--ff-only", "first")
        let change: [[String: Any]] = [["path": "a.txt", "names": [String](), "kind": "modified", "added": 1, "removed": 0]]
        let recorded = try decoded([
            made("first", in: repo, gone: true, commits: [first], files: change),
            made("second", in: repo, gone: true, commits: [second], files: change),
            made("unused", in: repo, gone: true, files: []),
        ])

        // One row for the file both changed, and none for edits made in worktrees that are gone.
        let main = repo.url.path
        let inside = ["first/a.txt", "unused/b.txt"].map { FileDiff(path: main + "/.worktrees/" + $0, added: 5) }
        for isRunning in [true, false] {
            #expect(recorded.files(with: inside, in: main, isRunning: isRunning).map(\.absolutePath) == [main + "/a.txt"])
        }
        #expect(recorded.diffs.map(\.added) == [2])
        #expect(RecordedChanges.checkedPaths(recorded.diffs, recorded: recorded, in: main).isEmpty)
        #expect(recorded.toAsk?.worktrees.count == 2)

        let provider = GitDiffProvider()
        #expect(await provider.mergeState(of: recorded) == .unmerged(base: "master"))
        try repo.git("merge", "-q", "--ff-only", "second")
        #expect(await provider.mergeState(of: recorded) == .merged(base: "master", pushed: nil))
        // Merged isn't said while Git can't speak for one of them.
        let lost = try decoded([
            made("first", in: repo, gone: true, commits: [first], files: change),
            made("lost", in: repo, gone: true, commits: [String(repeating: "a", count: 40)], files: change),
        ])
        #expect(await provider.mergeState(of: lost) == nil)

        // An edit in the main checkout is not one of theirs, though the file is.
        let store = SessionChangesStore(sessionDirectory: main)
        store.setRecordedChanges(recorded, isRunning: false)
        await store.loadRecordedPatches()
        #expect(store.files(for: .session).map(\.added) == [2])
        #expect(store.files(for: .session).first?.hunks.count == 2)
        let edit = FileDiff(path: "a.txt", absolutePath: main + "/a.txt", added: 9)
        #expect(recorded.files(with: [edit], in: main, isRunning: false).map(\.added) == [2, 9])
        #expect(recorded.movedPaths([edit], in: main).isEmpty)
    }

    @Test func aWorktreeTheSessionMadeIsAskedWhileItIsThere() async throws {
        let repo = try Repo(branch: "master")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        try repo.commit("a.txt", "one\n")
        try repo.git("worktree", "add", "-q", "-b", "topic", ".worktrees/topic")
        let file = repo.url.path + "/.worktrees/topic/a.txt"
        try "two\n".write(toFile: file, atomically: true, encoding: .utf8)
        let recorded = try decoded([
            made("topic", in: repo, gone: false, uncommitted: true, files: [
                ["path": "a.txt", "names": [String](), "kind": "modified", "added": 1, "removed": 1]
            ])
        ])
        #expect(recorded.diffs.map(\.absolutePath) == [file])
        #expect(await GitDiffProvider().mergeState(of: recorded) == .uncommitted(base: "master"))
        #expect(await GitDiffProvider().recordedPatches(of: recorded)?[file]?.added == 1)

        // While the worktree still exists, its recorded base branch is used rather than defaulting to master.
        try repo.git("checkout", "-q", "-b", "dev")
        try repo.git("worktree", "add", "-q", "-b", "feat", ".worktrees/feat", "dev")
        let featFile = repo.url.path + "/.worktrees/feat/b.txt"
        try "b\n".write(toFile: featFile, atomically: true, encoding: .utf8)
        try repo.git("-C", ".worktrees/feat", "add", "-A")
        try repo.git("-C", ".worktrees/feat", "commit", "-q", "-m", "feat")
        let commit = try repo.git("-C", ".worktrees/feat", "rev-parse", "HEAD")
        try repo.git("merge", "-q", "--ff-only", "feat")
        let devRecorded = try decoded([
            [
                "version": 1, "root": repo.url.path + "/.worktrees/feat", "main": repo.url.path,
                "base": "dev", "head": commit, "uncommitted": false, "merged": true, "pushed": NSNull(),
                "unlanded": [String](), "commits": [commit], "gone": false,
                "files": [["path": "b.txt", "names": [String](), "kind": "added", "added": 1, "removed": 0]],
            ]
        ])
        #expect(await GitDiffProvider().mergeState(of: devRecorded) == .merged(base: "dev", pushed: nil))
    }

    @Test func theEditStreamHasFilesOnlyShellCommandsChanged() {
        func diff(_ path: String, at seconds: TimeInterval, id: String? = nil, patch: String = "p") -> FileDiff {
            FileDiff(id: id, path: path, rawPatch: patch, lastModifiedAt: Date(timeIntervalSince1970: seconds))
        }
        let edits = [diff("a", at: 10, id: "e1"), diff("b", at: 20, id: "e2"), diff("a", at: 30, id: "e3")]
        let files = [diff("late", at: 40), diff("a", at: 30), diff("b", at: 20), diff("mid", at: 15), diff("unread", at: 1, patch: "")]
        #expect(InspectorFiles.editStream(edits, files: files).map(\.id) == ["e1", "mid", "e2", "e3", "late"])
        #expect(InspectorFiles.editStream([], files: files).map(\.id) == ["mid", "b", "a", "late"])
    }

    @Test func theBranchIsComparedWithTheCopyOfItsBaseItStartedFrom() async throws {
        let repo = try Repo(branch: "main")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        let provider = GitDiffProvider()
        try repo.commit("first.txt", "first\n")
        // Someone else's commit is on origin; the local main is behind it.
        try repo.git("checkout", "-q", "-b", "topic")
        try repo.commit("theirs.txt", "theirs\n")
        try repo.git("update-ref", "refs/remotes/origin/main", "HEAD")
        try repo.commit("mine.txt", "mine\n")
        let behind = await provider.fetchBranchDiff(in: repo.url.path)
        #expect(behind.files.map(\.path) == ["mine.txt"])
        #expect(behind.baseBranchName == "main")

        // A repository whose default branch isn't its leftover `main`.
        try repo.git("update-ref", "refs/remotes/origin/dev", "HEAD")
        try repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/dev")
        try repo.commit("later.txt", "later\n")
        let dev = await provider.fetchBranchDiff(in: repo.url.path)
        #expect(dev.files.map(\.path) == ["later.txt"])
        #expect(dev.baseBranchName == "origin/dev")
    }

    @Test func aRenamedDefaultBranchLeftInOriginHeadIsNotTheBase() async throws {
        let repo = try Repo(branch: "main")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        try repo.commit("first.txt", "first\n")
        try repo.git("update-ref", "refs/remotes/origin/master", "HEAD")
        try repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/master")
        try repo.commit("theirs.txt", "theirs\n")
        try repo.git("checkout", "-q", "-b", "topic")
        try repo.commit("mine.txt", "mine\n")
        let branch = await GitDiffProvider().fetchBranchDiff(in: repo.url.path)
        #expect(branch.baseBranchName == "main")
        #expect(branch.files.map(\.path) == ["mine.txt"])
    }

    @Test func aWorktreeUnderTmpIsTheSameByEitherName() throws {
        let main = URL(fileURLWithPath: "/tmp/pcode-private-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: main) }
        // As Python resolves it.
        let named = "/private" + main.path
        let sessions = main.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions.appendingPathComponent("s1"), withIntermediateDirectories: true)
        let json: [String: Any] = [
            "version": 1, "root": named, "main": named, "base": "", "head": "", "uncommitted": true, "merged": false,
            "pushed": NSNull(), "unlanded": [String](), "commits": [String](),
            "files": [["path": "a.py", "names": [String](), "kind": "modified", "added": 5, "removed": 0]],
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: sessions.appendingPathComponent("s1/changes.json"))
        let recorded = try #require(RecordedChanges.load(sessionID: "s1", sessions: sessions))
        for path in [main.path, named] {
            let edit = FileDiff(path: "a.py", absolutePath: path + "/a.py", added: 5)
            #expect(recorded.files(with: [edit], in: main.path, isRunning: false).map(\.added) == [5])
        }
    }

    @Test func theMainBranchIsComparedWithItsRemoteNotALeftoverBranch() async throws {
        let repo = try Repo(branch: "master")
        defer { try? FileManager.default.removeItem(at: repo.url) }
        let provider = GitDiffProvider()
        try repo.commit("first.txt", "first\n")
        try repo.git("branch", "main")
        try repo.commit("second.txt", "second\n")
        #expect(await provider.fetchBranchDiff(in: repo.url.path).files.isEmpty)
        try repo.git("update-ref", "refs/remotes/origin/master", "HEAD")
        try repo.commit("unpushed.txt", "unpushed\n")
        let unpushed = await provider.fetchBranchDiff(in: repo.url.path)
        #expect(unpushed.files.map(\.path) == ["unpushed.txt"])
        #expect(unpushed.baseBranchName == "origin/master")
    }
}
