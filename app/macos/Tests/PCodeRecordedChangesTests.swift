import Foundation
import Testing

@testable import Pcode

@MainActor
struct PCodeRecordedChangesTests {
    private func recorded(root: URL, main: URL, head: String = "", unlanded: [String] = [], uncommitted: Bool = false, merged: Bool = false)
        throws -> PCodeRecordedChanges {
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
        return try #require(PCodeRecordedChanges.load(sessionID: "s1", sessions: sessions))
    }

    @Test func gitsFilesReplaceTheEditToolsInsideTheWorktree() throws {
        let main = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-main-\(UUID().uuidString)")
        let root = main.appendingPathComponent(".worktrees/s1")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: main) }
        let edits = [
            PCodeFileDiff(path: "src/a.py", added: 1),
            PCodeFileDiff(path: "src/new.py", added: 1),
            PCodeFileDiff(path: "/elsewhere/b.py", absolutePath: "/elsewhere/b.py", added: 3),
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
        let files = gone.files(with: [edits[0], PCodeFileDiff(path: "src/old.py", added: 9), edits[2]], in: main.path, isRunning: false)
        #expect(files.map(\.added) == [7, 3])
        #expect(files[0].absolutePath == main.path + "/src/a.py")
        #expect(PCodeRecordedChanges.checkedPaths(files, recorded: gone, in: main.path) == ["/elsewhere/b.py"])
        #expect(gone.movedPaths(edits, in: main.path) == [main.path + "/src/a.py"])
        #expect(here.movedPaths(edits, in: root.path).isEmpty)
        let glance = PCodeWorkGlance(
            work: PCodeSessionResults.build(
                tree: PCodeConversationTree(), changes: gone.diffs, mergeState: .merged(base: "master", pushed: true)).work)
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
        let provider = PCodeGitDiffProvider()
        func state(head: String = head, commit: String? = nil, uncommitted: Bool = false, merged: Bool = false) async throws -> PCodeMergeState? {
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
}
