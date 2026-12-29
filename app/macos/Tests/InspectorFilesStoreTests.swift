import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import CodeEditTextView
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct InspectorFilesStoreTests {
    @Test func parseReadFileReferences() {
        let plain = ReadFileReference.parse(detail: "src/pcode/app.py")
        #expect(plain == ReadFileReference(path: "src/pcode/app.py", startLine: nil, endLine: nil))

        let singleLine = ReadFileReference.parse(detail: "src/pcode/app.py:42")
        #expect(singleLine == ReadFileReference(path: "src/pcode/app.py", startLine: 42, endLine: 42))

        let range = ReadFileReference.parse(detail: "src/pcode/app.py:L10-L25")
        #expect(range == ReadFileReference(path: "src/pcode/app.py", startLine: 10, endLine: 25))

        let parens = ReadFileReference.parse(detail: "app/macos/Sources/PCode.swift (lines 5-18)")
        #expect(parens == ReadFileReference(path: "app/macos/Sources/PCode.swift", startLine: 5, endLine: 18))

        let writeSummary = ReadFileReference.parse(detail: "docs/plan.md → 42 lines written · 1234 chars")
        #expect(writeSummary == ReadFileReference(path: "docs/plan.md", startLine: nil, endLine: nil))

        let readSummary = ReadFileReference.parse(detail: "src/app.py → lines 10–25 · 16 lines")
        #expect(readSummary == ReadFileReference(path: "src/app.py", startLine: 10, endLine: 25))

        #expect(ReadFileReference.parse(detail: "path unavailable") == nil)
        #expect(ReadFileReference.parse(detail: "path unavailable → 10 lines") == nil)
        #expect(ReadFileReference.parse(detail: "   ") == nil)
        #expect(ReadFileReference.isReadFileTool("read_file"))
        #expect(ReadFileReference.isReadFileTool("view_file"))
        #expect(!ReadFileReference.isReadFileTool("edit_file"))
        #expect(!ReadFileReference.isReadFileTool("write_file"))

        #expect(ReadFileReference.isWriteFileTool("write_file"))
        #expect(ReadFileReference.isWriteFileTool("write"))
        #expect(ReadFileReference.isWriteFileTool("create"))
        #expect(ReadFileReference.isWriteFileTool("save_file"))
        #expect(!ReadFileReference.isWriteFileTool("read_file"))

        #expect(ReadFileReference.isInspectableFileTool("read_file"))
        #expect(ReadFileReference.isInspectableFileTool("write_file"))
        #expect(ReadFileReference.isInspectableFileTool("edit_file"))
        #expect(!ReadFileReference.isInspectableFileTool("shell"))
    }

    @Test @MainActor func markdownDetectionAndReaderModeToggle() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-files-md-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        #expect(OpenFileBuffer.isMarkdownPath("README.md"))
        #expect(OpenFileBuffer.isMarkdownPath("/tmp/notes.MARKDOWN"))
        #expect(OpenFileBuffer.isMarkdownPath("docs/guide.mdx"))
        #expect(!OpenFileBuffer.isMarkdownPath("src/app.swift"))

        let mdURL = tempDir.appendingPathComponent("plan.md")
        let swiftURL = tempDir.appendingPathComponent("main.swift")
        try "# Heading\n\nBody text\n".write(to: mdURL, atomically: true, encoding: .utf8)
        try "let x = 1\n".write(to: swiftURL, atomically: true, encoding: .utf8)

        let savedDefault = UserDefaults.standard.object(forKey: InspectorFilesStore.markdownReaderModeKey)
        defer {
            if let savedDefault {
                UserDefaults.standard.set(savedDefault, forKey: InspectorFilesStore.markdownReaderModeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: InspectorFilesStore.markdownReaderModeKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: InspectorFilesStore.markdownReaderModeKey)

        let store = InspectorFilesStore(sessionDirectory: tempDir.path)
        #expect(store.markdownReaderMode == true)
        store.markdownReaderMode = false
        #expect(UserDefaults.standard.bool(forKey: InspectorFilesStore.markdownReaderModeKey) == false)

        let reloadedStore = InspectorFilesStore(sessionDirectory: tempDir.path)
        #expect(reloadedStore.markdownReaderMode == false)

        reloadedStore.markdownReaderMode = true
        #expect(UserDefaults.standard.bool(forKey: InspectorFilesStore.markdownReaderModeKey) == true)

        let mdBuf = store.openFile(path: "plan.md")
        #expect(mdBuf?.isMarkdown == true)
        let swiftBuf = store.openFile(path: "main.swift")
        #expect(swiftBuf?.isMarkdown == false)
    }

    @Test @MainActor func sourceWrappingIsOptInPerSession() {
        let directory = FileManager.default.temporaryDirectory.path
        let store = InspectorFilesStore(sessionDirectory: directory)
        #expect(!store.effectiveSourceWrap)
        store.wrapSourceLines = true
        #expect(store.effectiveSourceWrap)
        #expect(!InspectorFilesStore(sessionDirectory: directory).wrapSourceLines)
    }

    @Test func inspectorFileLinkTargetPreservesLineRanges() {
        let rangeURL = URL(string: "file:///Users/dev/ComposerView.swift#L540-L555")!
        let target = ExternalEditor.inspectorFileTarget(for: rangeURL, fileExists: { _ in true })
        #expect(target == ExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/ComposerView.swift",
            startLine: 540,
            endLine: 555
        ))

        let singleURL = URL(string: "file:///Users/dev/app.py#L42")!
        let single = ExternalEditor.inspectorFileTarget(for: singleURL, fileExists: { _ in true })
        #expect(single == ExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: 42,
            endLine: 42
        ))

        let plainURL = URL(string: "file:///Users/dev/README.md")!
        let plain = ExternalEditor.inspectorFileTarget(for: plainURL, fileExists: { _ in true })
        #expect(plain == ExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/README.md",
            startLine: nil,
            endLine: nil
        ))

        let colRangeURL = URL(string: "file:///Users/dev/app.py#L10C4-L20C8")!
        let colRange = ExternalEditor.inspectorFileTarget(for: colRangeURL, fileExists: { _ in true })
        #expect(colRange == ExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: 10,
            endLine: 20
        ))

        let reversedURL = URL(string: "file:///Users/dev/app.py#L25-L10")!
        let reversed = ExternalEditor.inspectorFileTarget(for: reversedURL, fileExists: { _ in true })
        #expect(reversed == ExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: 25,
            endLine: 25
        ))

        let zeroURL = URL(string: "file:///Users/dev/app.py#L0-L10")!
        let zero = ExternalEditor.inspectorFileTarget(for: zeroURL, fileExists: { _ in true })
        #expect(zero == ExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: nil,
            endLine: nil
        ))

        let remoteURL = URL(string: "file://evil.com/etc/passwd")!
        #expect(ExternalEditor.inspectorFileTarget(for: remoteURL, fileExists: { _ in true }) == nil)
    }

    @Test func canOpenInInspectorFilesFiltersNonTextDirectoriesAndLargeFiles() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-can-open-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let textFile = tempDir.appendingPathComponent("notes.md")
        try "# Hello\n".write(to: textFile, atomically: true, encoding: .utf8)
        #expect(ExternalEditor.canOpenInInspectorFiles(atPath: textFile.path) == true)

        let pngFile = tempDir.appendingPathComponent("img.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: pngFile)
        #expect(ExternalEditor.canOpenInInspectorFiles(atPath: pngFile.path) == false)

        #expect(ExternalEditor.canOpenInInspectorFiles(atPath: tempDir.path) == false)
        #expect(ExternalEditor.canOpenInInspectorFiles(atPath: tempDir.appendingPathComponent("missing.txt").path) == false)

        let hugeFile = tempDir.appendingPathComponent("huge.log")
        let overLimit = Int(InspectorFilesStore.maxEditableFileBytes) + 16
        try Data(repeating: 0x41, count: overLimit).write(to: hugeFile)
        #expect(ExternalEditor.canOpenInInspectorFiles(atPath: hugeFile.path) == false)
    }

    @Test @MainActor func oversizedLineSuppressesWrappingOnlyForThatFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = InspectorFilesStore(sessionDirectory: file.deletingLastPathComponent().path)
        store.wrapSourceLines = true
        let long = "<script>\n" + String(repeating: "a", count: 1_527_273) + "\n</script>"
        try long.write(to: file, atomically: true, encoding: .utf8)
        _ = store.openFile(path: file.path)
        #expect(store.activeBuffer?.text == long)
        #expect(!store.effectiveSourceWrap && store.wrapSourceLines)
        try String(repeating: "short line\r\n", count: 10000).write(to: file, atomically: true, encoding: .utf8)
        store.recheckActiveFileOnDisk()
        #expect(store.effectiveSourceWrap)
        try long.write(to: file, atomically: true, encoding: .utf8)
        store.recheckActiveFileOnDisk()
        #expect(!store.effectiveSourceWrap)
    }

    @Test @MainActor func openEditSaveAndReloadBuffer() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-files-store-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("hello.swift")
        try "let a = 1\nlet b = 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let store = InspectorFilesStore(sessionDirectory: tempDir.path)
        let opened = store.openFile(path: "hello.swift", line: 2, endLine: 2)
        #expect(opened != nil)
        #expect(store.activeFilePath == fileURL.standardizedFileURL.path)
        #expect(store.activeBuffer?.displayPath == "hello.swift")
        #expect(store.activeBuffer?.isDirty == false)
        #expect(store.activeBuffer?.highlightedLineRange == 2...2)
        #expect(store.activeBuffer?.lineReference?.text == "@hello.swift:L2")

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

        let store = InspectorFilesStore(sessionDirectory: tempDir.path)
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
        _ path: String, kind: FileChangeKind = .modified, added: Int = 1, removed: Int = 0,
        at seconds: TimeInterval, id: String? = nil, streaming: Bool = false
    ) -> FileDiff {
        FileDiff(
            id: id, path: path, kind: kind, added: added, removed: removed,
            lastModifiedAt: Date(timeIntervalSince1970: seconds), isStreaming: streaming)
    }

    @Test func changedRowsAreMostRecentFirstWithParentsOnlyOnCollision() {
        let rows = InspectorFiles.changedRows(from: [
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
        let tied = InspectorFiles.changedRows(from: [
            Self.diff("b.swift", at: 5), Self.diff("a.swift", at: 5), Self.diff("c.swift", at: 5),
        ])
        #expect(tied.map(\.path) == ["b.swift", "a.swift", "c.swift"])

        // The session's edit stream has one entry per edit: a file is listed once, with the
        // counts of all its edits and the newest one's status.
        let stream = InspectorFiles.changedRows(from: [
            Self.diff("a.swift", kind: .added, added: 4, at: 1, id: "e1"),
            Self.diff("b.swift", added: 2, removed: 1, at: 2, id: "e2"),
            Self.diff("a.swift", added: 3, removed: 2, at: 3, id: "e3", streaming: true),
        ])
        #expect(stream.map(\.path) == ["a.swift", "b.swift"])
        #expect(stream[0].added == 7 && stream[0].removed == 2)
        #expect(stream[0].kind == .modified)
        #expect(stream[0].isStreaming)
        #expect(!stream[1].isStreaming)
        #expect(InspectorFiles.changedRows(from: []).isEmpty)
    }

    @Test func treeMarksCoverChangedFilesAndTheirDirectories() {
        let marks = InspectorFiles.treeMarks(
            for: [
                Self.diff("src/auth/Token.swift", at: 1),
                Self.diff("README.md", kind: .added, at: 2),
                FileDiff(path: "elsewhere.txt", absolutePath: "/other/elsewhere.txt", kind: .deleted),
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
        #expect(InspectorFiles.treeMarks(for: [], sessionDirectory: "/repo") == .none)
        // A relative path with nowhere to resolve against is skipped rather than guessed.
        #expect(InspectorFiles.treeMarks(for: [Self.diff("a.swift", at: 1)], sessionDirectory: nil) == .none)
    }

    @Test func directoriesToRevealAreOutermostFirst() {
        #expect(InspectorFiles.directoriesToReveal("/repo/src/auth/Token.swift", under: "/repo")
            == ["/repo/src", "/repo/src/auth"])
        #expect(InspectorFiles.directoriesToReveal("/repo/README.md", under: "/repo").isEmpty)
        #expect(InspectorFiles.directoriesToReveal("/elsewhere/x.swift", under: "/repo").isEmpty)
        // A sibling whose name merely starts with the root's is not inside it.
        #expect(InspectorFiles.directoriesToReveal("/repo-two/src/x.swift", under: "/repo").isEmpty)
    }

    @Test func viewerDiffsFollowTheListAndScope() {
        let older = Self.diff("src/A.swift", at: 1)
        let newer = Self.diff("src/B.swift", at: 2)
        let stream = [
            Self.diff("src/A.swift", at: 1, id: "e1"), Self.diff("src/B.swift", at: 2, id: "e2"),
        ]
        func diffs(
            _ filter: FileListFilter, _ scope: DiffScope, _ mode: SessionDiffViewMode,
            source: String? = nil
        ) -> [String] {
            InspectorFiles.viewerDiffs(
                filter: filter, scope: scope, sessionMode: mode, scopeFiles: [older, newer],
                streamEdits: stream, sourcePath: source, sessionDirectory: "/repo"
            ).map(\.id)
        }
        // Changed, per file: every changed file, in the list's order.
        #expect(diffs(.changed, .session, .files) == ["src/B.swift", "src/A.swift"])
        #expect(diffs(.changed, .branch, .stream) == ["src/B.swift", "src/A.swift"])
        // Changed, the session's edits as they happen: oldest first, one per edit.
        #expect(diffs(.changed, .session, .stream) == ["e1", "e2"])
        // All: only the selected file's diff, by-file even while the session streams.
        #expect(diffs(.all, .session, .stream, source: "/repo/src/A.swift") == ["src/A.swift"])
        #expect(diffs(.all, .session, .files, source: "/repo/src/Unchanged.swift").isEmpty)
        #expect(diffs(.all, .session, .files).isEmpty)

        #expect(InspectorFiles.diff(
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

        let store = InspectorFilesStore(sessionDirectory: tempDir.path)
        store.refreshTree()
        #expect(store.treeEntries.map(\.name) == ["src"])

        store.revealInTree("src/auth/Token.swift")
        #expect(store.treeEntries.map(\.name) == ["src", "auth", "Token.swift"])
        #expect(store.treeEntries.map(\.depth) == [0, 1, 2])
    }

    @Test @MainActor func untrustedLSPBannerScopeAndTrustAction() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-files-trust-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try "# README\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "fn main() {}\n".write(to: repo.appendingPathComponent("main.fakelang"), atomically: true, encoding: .utf8)

        let trust = FolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let config = LSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [LSPCommand("pcode-no-such-language-server")], rootMarkers: [".git"]
        )
        let lsp = LSPManager(
            sessionDirectory: repo.path,
            registry: LSPRegistry(servers: [config]),
            environment: LSPEnvironment(capture: { _ in ["PATH": "/nonexistent"] }),
            folderTrust: trust,
            notificationCenter: NotificationCenter()
        )
        defer { lsp.reloadRegistry(LSPRegistry(servers: [])) }

        let store = InspectorFilesStore(sessionDirectory: repo.path, lsp: lsp)

        // Files without a matching language server do not show the untrusted LSP banner.
        _ = store.openFile(path: "README.md")
        #expect(store.untrustedLSPScopePath == nil)

        // Opening a file with a matching server in an untrusted repo surfaces the banner scope.
        _ = store.openFile(path: "main.fakelang")
        let expectedScope = trust.resolvePath(repo.path)
        #expect(store.untrustedLSPScopePath == expectedScope)

        // Clicking "Trust Folder" persists trust and clears the banner immediately.
        let status = store.trustLSPFolder(scopePath: expectedScope)
        #expect(status.trusted == true)
        #expect(store.untrustedLSPScopePath == nil)
        #expect(trust.isTrusted(repo.path) == true)
    }

    @Test @MainActor func requestCloseFilePromptsOnlyForDirtyBuffersAndHandlesAllChoices() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-dirty-close-\(UUID().uuidString)", isDirectory: true)
        let subDir = tempDir.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let cleanURL = tempDir.appendingPathComponent("clean.swift")
        let dirtyURL = tempDir.appendingPathComponent("dirty.swift")
        let failURL = subDir.appendingPathComponent("fail.swift")
        try "let clean = 1\n".write(to: cleanURL, atomically: true, encoding: .utf8)
        try "let v = 1\n".write(to: dirtyURL, atomically: true, encoding: .utf8)
        try "let f = 1\n".write(to: failURL, atomically: true, encoding: .utf8)

        let store = InspectorFilesStore(sessionDirectory: tempDir.path)
        var promptedPaths: [String] = []
        var nextChoice: InspectorFilesStore.DirtyCloseChoice = .cancel
        store.confirmCloseDirtyFile = { buffer, completion in
            promptedPaths.append(buffer.path)
            completion(nextChoice)
        }

        // Clean buffer closes immediately with no confirmation prompt.
        let clean = try #require(store.openFile(path: "clean.swift"))
        store.requestCloseFile(path: clean.path)
        #expect(promptedPaths.isEmpty)
        #expect(store.openBuffers.isEmpty)

        // Dirty buffer + Cancel keeps buffer open, dirty, and leaves disk untouched.
        let dirty = try #require(store.openFile(path: "dirty.swift"))
        store.updateText("let v = 2\n", for: dirty.path)
        nextChoice = .cancel
        store.requestCloseFile(path: dirty.path)
        #expect(promptedPaths == [dirty.path])
        #expect(store.openBuffers.count == 1)
        #expect(store.activeBuffer?.isDirty == true)
        #expect(try String(contentsOf: dirtyURL, encoding: .utf8) == "let v = 1\n")

        // Dirty buffer + Discard closes buffer and leaves disk untouched.
        nextChoice = .discard
        store.requestCloseFile(path: dirty.path)
        #expect(store.openBuffers.isEmpty)
        #expect(try String(contentsOf: dirtyURL, encoding: .utf8) == "let v = 1\n")

        // Dirty buffer + Save & Close writes edits to disk before closing.
        let reopened = try #require(store.openFile(path: "dirty.swift"))
        store.updateText("let v = 3\n", for: reopened.path)
        nextChoice = .saveAndClose
        store.requestCloseFile(path: reopened.path)
        #expect(store.openBuffers.isEmpty)
        #expect(store.lastSaveError == nil)
        #expect(try String(contentsOf: dirtyURL, encoding: .utf8) == "let v = 3\n")

        // Dirty buffer + Save & Close when save fails keeps buffer open, activates it, and surfaces error.
        let failBuf = try #require(store.openFile(path: "nested/fail.swift"))
        let otherBuf = try #require(store.openFile(path: "clean.swift"))
        #expect(store.activeFilePath == otherBuf.path)
        store.updateText("let f = 99\n", for: failBuf.path)
        try fm.removeItem(at: subDir) // Parent directory missing -> atomic save fails.
        nextChoice = .saveAndClose
        store.requestCloseFile(path: failBuf.path)
        #expect(store.openBuffers.contains(where: { $0.path == failBuf.path }))
        #expect(store.openBuffers.first(where: { $0.path == failBuf.path })?.isDirty == true)
        #expect(store.activeFilePath == failBuf.path)
        #expect(store.lastSaveError?.hasPrefix("Save failed:") == true)
        store.dismissSaveError()
        #expect(store.lastSaveError == nil)

        // Alert response mapping matches Save & Close / Discard Changes / Cancel button order.
        #expect(InspectorFilesStore.dirtyCloseChoice(for: .alertFirstButtonReturn) == .saveAndClose)
        #expect(InspectorFilesStore.dirtyCloseChoice(for: .alertSecondButtonReturn) == .discard)
        #expect(InspectorFilesStore.dirtyCloseChoice(for: .alertThirdButtonReturn) == .cancel)
    }

    @Test func segmentBadgeContrastIsReadableInDarkAndLightModes() {
        #expect(InspectorFiles.segmentBadgeOpacity(selected: true, isDark: true) == 0.78)
        #expect(InspectorFiles.segmentBadgeOpacity(selected: false, isDark: true) == 0.90)
        #expect(InspectorFiles.segmentBadgeOpacity(selected: true, isDark: false) == 0.65)
        #expect(InspectorFiles.segmentBadgeOpacity(selected: false, isDark: false) == 0.78)
        #expect(
            InspectorFiles.segmentBadgeOpacity(selected: true, isDark: true)
                > InspectorFiles.segmentBadgeOpacity(selected: true, isDark: false)
        )
        #expect(
            InspectorFiles.segmentBadgeOpacity(selected: false, isDark: true)
                > InspectorFiles.segmentBadgeOpacity(selected: false, isDark: false)
        )
    }

    @Test @MainActor func sourceEditorScrollViewConfigurationAndHorizontalOverflowCue() {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let documentView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
        scrollView.documentView = documentView

        SourceEditorClipCoordinator.configureScrollView(scrollView, wrapLines: false, backgroundColor: .black)
        #expect(scrollView.clipsToBounds == true)
        #expect(scrollView.hasHorizontalScroller == true)
        #expect(scrollView.autohidesScrollers == true)
        #expect(scrollView.drawsBackground == true)

        let coordinator = SourceEditorClipCoordinator()
        var reported: [Bool] = []
        coordinator.onOverflowChanged = { reported.append($0) }

        // Unwrapped wide line overflows right edge.
        coordinator.syncOverflow(in: scrollView, wrapLines: false)
        #expect(coordinator.hasTrailingOverflow == true)
        #expect(reported == [true])

        // Scrolling to the right edge clears the trailing overflow cue.
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 500, y: 0))
        coordinator.syncOverflow(in: scrollView, wrapLines: false)
        #expect(coordinator.hasTrailingOverflow == false)
        #expect(reported == [true, false])

        // Scrolling back restores the cue; enabling line wrap clears it and hides horizontal scroller.
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: 0))
        coordinator.syncOverflow(in: scrollView, wrapLines: false)
        #expect(coordinator.hasTrailingOverflow == true)

        coordinator.syncOverflow(in: scrollView, wrapLines: true)
        #expect(scrollView.hasHorizontalScroller == false)
        #expect(coordinator.hasTrailingOverflow == false)

        // Pure boundary checks.
        #expect(!SourceEditorClipCoordinator.hasHorizontalOverflow(documentWidth: 300, visibleMaxX: 300, wrapLines: false))
        #expect(SourceEditorClipCoordinator.hasHorizontalOverflow(documentWidth: 305, visibleMaxX: 300, wrapLines: false))
        #expect(!SourceEditorClipCoordinator.hasHorizontalOverflow(documentWidth: 305, visibleMaxX: 300, wrapLines: true))
    }

    @Test @MainActor func realCodeEditSourceViewerExpandsUnwrappedWideLineAndQuiescesLayout() throws {
        let wideLine = "let longUnwrappedLine = " + String(repeating: "\"discount_percentage_item_\", ", count: 16)
        let coordinator = SourceEditorClipCoordinator()
        var reported: [Bool] = []
        coordinator.onOverflowChanged = { reported.append($0) }

        let fg = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        let bg = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1)
        let muted = NSColor(srgbRed: 0.5, green: 0.5, blue: 0.55, alpha: 1)
        let lineHi = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.2, alpha: 1)
        let sel = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        let appearance = SourceEditorConfiguration.Appearance(
            theme: EditorTheme(
                text: .init(color: fg),
                insertionPoint: fg,
                invisibles: .init(color: muted),
                background: bg,
                lineHighlight: lineHi,
                selection: sel,
                keywords: .init(color: fg),
                commands: .init(color: fg),
                types: .init(color: fg),
                attributes: .init(color: fg),
                variables: .init(color: fg),
                values: .init(color: fg),
                numbers: .init(color: fg),
                strings: .init(color: fg),
                characters: .init(color: fg),
                comments: .init(color: muted)
            ),
            useThemeBackground: true,
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            lineHeightMultiple: 1.38,
            wrapLines: false,
            tabWidth: 4,
            bracketPairEmphasis: .flash
        )
        let peripherals = SourceEditorConfiguration.Peripherals(
            showGutter: true,
            showMinimap: false,
            showReformattingGuide: false,
            showFoldingRibbon: false
        )
        let controller = TextViewController(
            string: wideLine,
            language: .default,
            configuration: SourceEditorConfiguration(appearance: appearance, peripherals: peripherals),
            cursorPositions: [],
            highlightProviders: [],
            coordinators: [coordinator]
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        window.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        defer { window.contentView = nil }

        let scrollView = try #require(controller.scrollView)
        let textView = try #require(controller.textView)

        coordinator.controllerDidAppear(controller: controller)
        controller.view.layoutSubtreeIfNeeded()
        coordinator.syncOverflow(forceNotify: true, resetTrackedWidth: true)

        // Expanded past the 320pt viewport and showing the trailing overflow cue.
        #expect(scrollView.hasHorizontalScroller == true)
        #expect(textView.frame.width > 360)
        #expect(coordinator.hasTrailingOverflow == true)
        #expect(reported.last == true)

        // Critical quiescence check: calling updateFrameIfNeeded() on this short, wide file
        // must return false so TextLayoutManager height updates never trigger a layout loop.
        #expect(textView.updateFrameIfNeeded() == false)
        let settledWidth = textView.frame.width

        // Scrolling horizontally preserves origin.x and clears the fade at the trailing edge.
        scrollView.contentView.scroll(to: NSPoint(x: 150, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.updatedViewport(scrollView.contentView.bounds)
        coordinator.syncOverflow()
        #expect(abs(scrollView.contentView.bounds.origin.x - 150) < 0.5)
        #expect(abs(textView.frame.width - settledWidth) < 0.5)
        #expect(coordinator.hasTrailingOverflow == true)

        let rightEndX = max(0, textView.frame.width - scrollView.contentView.bounds.width)
        scrollView.contentView.scroll(to: NSPoint(x: rightEndX, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.updatedViewport(scrollView.contentView.bounds)
        coordinator.syncOverflow()
        #expect(abs(scrollView.contentView.bounds.origin.x - rightEndX) < 0.5)
        #expect(coordinator.hasTrailingOverflow == false)

        // Enabling line wrap restores normal wrapped width and turns off overflow.
        controller.configuration.appearance.wrapLines = true
        coordinator.syncOverflow(forceNotify: true, resetTrackedWidth: true)
        #expect(scrollView.hasHorizontalScroller == false)
        #expect(abs(textView.frame.width - scrollView.contentSize.width) < 1.0)
        #expect(coordinator.hasTrailingOverflow == false)
    }

    @Test @MainActor func untrustedLSPBannerWrapsFullWarningAtNarrowInspectorWidth() {
        #expect(UntrustedLSPBanner.message.contains("untrusted"))
        let banner = UntrustedLSPBanner(scopePath: "/tmp/untrusted-repo", isDark: true, onTrust: {})
        let narrow = NSHostingController(rootView: banner)
            .sizeThatFits(in: CGSize(width: 320, height: 120))
        let wide = NSHostingController(rootView: banner)
            .sizeThatFits(in: CGSize(width: 540, height: 120))
        #expect(narrow.height > wide.height)
    }
}
