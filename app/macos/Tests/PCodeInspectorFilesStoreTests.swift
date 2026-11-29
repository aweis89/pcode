import Foundation
import Testing
@testable import Ghostty

struct PCodeInspectorFilesStoreTests {
    @Test func parseReadFileReferences() {
        let plain = PCodeReadFileReference.parse(detail: "src/pcode/app.py")
        #expect(plain == PCodeReadFileReference(path: "src/pcode/app.py", startLine: nil, endLine: nil))

        let singleLine = PCodeReadFileReference.parse(detail: "src/pcode/app.py:42")
        #expect(singleLine == PCodeReadFileReference(path: "src/pcode/app.py", startLine: 42, endLine: 42))

        let range = PCodeReadFileReference.parse(detail: "src/pcode/app.py:L10-L25")
        #expect(range == PCodeReadFileReference(path: "src/pcode/app.py", startLine: 10, endLine: 25))

        let parens = PCodeReadFileReference.parse(detail: "app/macos/PCode/PCode.swift (lines 5-18)")
        #expect(parens == PCodeReadFileReference(path: "app/macos/PCode/PCode.swift", startLine: 5, endLine: 18))

        #expect(PCodeReadFileReference.parse(detail: "path unavailable") == nil)
        #expect(PCodeReadFileReference.parse(detail: "   ") == nil)
        #expect(PCodeReadFileReference.isReadFileTool("read_file"))
        #expect(PCodeReadFileReference.isReadFileTool("view_file"))
        #expect(!PCodeReadFileReference.isReadFileTool("edit_file"))
    }

    @Test @MainActor func openEditSaveAndReloadBuffer() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-files-store-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("hello.swift")
        try "let a = 1\nlet b = 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let store = PCodeInspectorFilesStore(sessionDirectory: tempDir.path)
        let opened = store.openFile(path: "hello.swift", line: 2, endLine: 2)
        #expect(opened != nil)
        #expect(store.activeFilePath == fileURL.standardizedFileURL.path)
        #expect(store.activeBuffer?.displayPath == "hello.swift")
        #expect(store.activeBuffer?.isDirty == false)
        #expect(store.activeBuffer?.highlightedLineRange == 2...2)
        #expect(store.activeBuffer?.composerReference() == "@hello.swift:L2 ")

        store.updateText("let a = 1\nlet b = 42\n", for: fileURL.standardizedFileURL.path)
        #expect(store.activeBuffer?.isDirty == true)
        #expect(store.dirtyBufferCount == 1)

        #expect(store.saveActiveFile() == true)
        #expect(store.activeBuffer?.isDirty == false)
        let onDisk = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(onDisk == "let a = 1\nlet b = 42\n")

        // Simulate external agent edit while buffer is clean -> auto-reloads cleanly.
        try "let a = 1\nlet b = 99\n".write(to: fileURL, atomically: true, encoding: .utf8)
        store.recheckActiveFileOnDisk()
        #expect(store.activeBuffer?.text == "let a = 1\nlet b = 99\n")
        #expect(store.activeBuffer?.diskChangedConflict == false)

        // Simulate external agent edit while buffer is dirty -> flags conflict without clobbering.
        store.updateText("let a = 1\nlet b = 100\n", for: fileURL.standardizedFileURL.path)
        try "let a = 1\nlet b = 200\n".write(to: fileURL, atomically: true, encoding: .utf8)
        store.recheckActiveFileOnDisk()
        #expect(store.activeBuffer?.text == "let a = 1\nlet b = 100\n")
        #expect(store.activeBuffer?.diskChangedConflict == true)

        store.reloadFile(path: fileURL.standardizedFileURL.path)
        #expect(store.activeBuffer?.text == "let a = 1\nlet b = 200\n")
        #expect(store.activeBuffer?.diskChangedConflict == false)
        #expect(store.activeBuffer?.isDirty == false)
    }

    @Test @MainActor func binaryDetectionAndDirectoryTree() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-files-tree-\(UUID().uuidString)", isDirectory: true)
        let subDir = tempDir.appendingPathComponent("src", isDirectory: true)
        let ignoredDir = tempDir.appendingPathComponent("node_modules", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        try "print('hi')".write(to: subDir.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
        try "ignored".write(to: ignoredDir.appendingPathComponent("pkg.js"), atomically: true, encoding: .utf8)
        let binURL = tempDir.appendingPathComponent("blob.bin")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: binURL)

        let store = PCodeInspectorFilesStore(sessionDirectory: tempDir.path)
        store.refreshTree()
        #expect(store.treeEntries.map(\.name) == ["src", "blob.bin"])

        store.toggleDirectory(subDir.standardizedFileURL.path)
        #expect(store.treeEntries.map(\.name) == ["src", "main.py", "blob.bin"])

        let binBuf = store.openFile(path: "blob.bin")
        #expect(binBuf?.isBinary == true)
        #expect(binBuf?.canEdit == false)
    }

    // MARK: - The Files tab's list

    private static func diff(
        _ path: String, kind: PCodeFileChangeKind = .modified, added: Int = 1, removed: Int = 0,
        at seconds: TimeInterval, id: String? = nil, streaming: Bool = false
    ) -> PCodeFileDiff {
        PCodeFileDiff(
            id: id, path: path, kind: kind, added: added, removed: removed,
            lastModifiedAt: Date(timeIntervalSince1970: seconds), isStreaming: streaming)
    }

    @Test func changedRowsAreMostRecentFirstWithParentsOnlyOnCollision() {
        let rows = PCodeInspectorFiles.changedRows(from: [
            Self.diff("src/auth/Token.swift", added: 30, removed: 8, at: 10),
            Self.diff("README.md", kind: .added, added: 12, at: 40),
            Self.diff("tests/auth/Token.swift", kind: .deleted, added: 0, removed: 5, at: 30),
            Self.diff("Package.swift", at: 20),
        ])
        #expect(rows.map(\.path) == ["README.md", "tests/auth/Token.swift", "Package.swift", "src/auth/Token.swift"])
        #expect(rows.map(\.kind.badge) == ["A", "D", "M", "M"])
        // Only the two `Token.swift` rows need their directory to be told apart.
        #expect(rows.map(\.parentLabel) == [nil, "tests/auth", nil, "src/auth"])
        #expect(rows[3].added == 30 && rows[3].removed == 8)
        #expect(rows[3].accessibilityLabel == "Token.swift in src/auth, modified, 30 added, 8 removed")
        #expect(rows[0].accessibilityLabel == "README.md, added, 12 added")
    }

    @Test func changedRowsKeepInputOrderOnEqualTimesAndFoldRepeatedFiles() {
        // Git scopes can hand back files stamped at the same instant: their order holds.
        let tied = PCodeInspectorFiles.changedRows(from: [
            Self.diff("b.swift", at: 5), Self.diff("a.swift", at: 5), Self.diff("c.swift", at: 5),
        ])
        #expect(tied.map(\.path) == ["b.swift", "a.swift", "c.swift"])

        // The session's edit stream has one entry per edit: a file is listed once, with the
        // counts of all its edits and the newest one's status.
        let stream = PCodeInspectorFiles.changedRows(from: [
            Self.diff("a.swift", kind: .added, added: 4, at: 1, id: "e1"),
            Self.diff("b.swift", added: 2, removed: 1, at: 2, id: "e2"),
            Self.diff("a.swift", added: 3, removed: 2, at: 3, id: "e3", streaming: true),
        ])
        #expect(stream.map(\.path) == ["a.swift", "b.swift"])
        #expect(stream[0].added == 7 && stream[0].removed == 2)
        #expect(stream[0].kind == .modified)
        #expect(stream[0].isStreaming)
        #expect(!stream[1].isStreaming)
        #expect(PCodeInspectorFiles.changedRows(from: []).isEmpty)
    }

    @Test func treeMarksCoverChangedFilesAndTheirDirectories() {
        let marks = PCodeInspectorFiles.treeMarks(
            for: [
                Self.diff("src/auth/Token.swift", at: 1),
                Self.diff("README.md", kind: .added, at: 2),
                PCodeFileDiff(path: "elsewhere.txt", absolutePath: "/other/elsewhere.txt", kind: .deleted),
            ],
            sessionDirectory: "/repo")
        #expect(marks.kinds == [
            "/repo/src/auth/Token.swift": .modified,
            "/repo/README.md": .added,
            "/other/elsewhere.txt": .deleted,
        ])
        // Every folder down to the file, but not the session directory itself.
        #expect(marks.directories.contains("/repo/src"))
        #expect(marks.directories.contains("/repo/src/auth"))
        #expect(!marks.directories.contains("/repo"))
        #expect(PCodeInspectorFiles.treeMarks(for: [], sessionDirectory: "/repo") == .none)
        // A relative path with nowhere to resolve against is skipped rather than guessed.
        #expect(PCodeInspectorFiles.treeMarks(for: [Self.diff("a.swift", at: 1)], sessionDirectory: nil) == .none)
    }

    @Test func directoriesToRevealAreOutermostFirst() {
        #expect(PCodeInspectorFiles.directoriesToReveal("/repo/src/auth/Token.swift", under: "/repo")
            == ["/repo/src", "/repo/src/auth"])
        #expect(PCodeInspectorFiles.directoriesToReveal("/repo/README.md", under: "/repo").isEmpty)
        #expect(PCodeInspectorFiles.directoriesToReveal("/elsewhere/x.swift", under: "/repo").isEmpty)
        // A sibling whose name merely starts with the root's is not inside it.
        #expect(PCodeInspectorFiles.directoriesToReveal("/repo-two/src/x.swift", under: "/repo").isEmpty)
    }

    @Test func viewerDiffsFollowTheListAndScope() {
        let older = Self.diff("src/A.swift", at: 1)
        let newer = Self.diff("src/B.swift", at: 2)
        let stream = [
            Self.diff("src/A.swift", at: 1, id: "e1"), Self.diff("src/B.swift", at: 2, id: "e2"),
        ]
        func diffs(
            _ filter: PCodeFileListFilter, _ scope: PCodeDiffScope, _ mode: PCodeSessionDiffViewMode,
            source: String? = nil
        ) -> [String] {
            PCodeInspectorFiles.viewerDiffs(
                filter: filter, scope: scope, sessionMode: mode, scopeFiles: [older, newer],
                streamEdits: stream, sourcePath: source, sessionDirectory: "/repo"
            ).map(\.id)
        }
        // Changed, per file: every changed file, in the list's order.
        #expect(diffs(.changed, .session, .files) == ["src/B.swift", "src/A.swift"])
        #expect(diffs(.changed, .workingTree, .stream) == ["src/B.swift", "src/A.swift"])
        // Changed, the session's edits as they happen: oldest first, one per edit.
        #expect(diffs(.changed, .session, .stream) == ["e1", "e2"])
        // All: only the selected file's diff, by-file even while the session streams.
        #expect(diffs(.all, .session, .stream, source: "/repo/src/A.swift") == ["src/A.swift"])
        #expect(diffs(.all, .session, .files, source: "/repo/src/Unchanged.swift").isEmpty)
        #expect(diffs(.all, .session, .files).isEmpty)

        #expect(PCodeInspectorFiles.diff(
            forSourcePath: "/repo/src/../src/B.swift", in: [older, newer], sessionDirectory: "/repo")?.path
            == "src/B.swift")
    }

    @Test @MainActor func revealInTreeUnfoldsTheFilesDirectories() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-files-reveal-\(UUID().uuidString)", isDirectory: true)
        let nested = tempDir.appendingPathComponent("src/auth", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        try "x".write(to: nested.appendingPathComponent("Token.swift"), atomically: true, encoding: .utf8)

        let store = PCodeInspectorFilesStore(sessionDirectory: tempDir.path)
        store.refreshTree()
        #expect(store.treeEntries.map(\.name) == ["src"])

        store.revealInTree("src/auth/Token.swift")
        #expect(store.treeEntries.map(\.name) == ["src", "auth", "Token.swift"])
        #expect(store.treeEntries.map(\.depth) == [0, 1, 2])
    }
}
