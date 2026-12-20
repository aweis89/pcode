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

        let writeSummary = PCodeReadFileReference.parse(detail: "docs/plan.md → 42 lines written · 1234 chars")
        #expect(writeSummary == PCodeReadFileReference(path: "docs/plan.md", startLine: nil, endLine: nil))

        let readSummary = PCodeReadFileReference.parse(detail: "src/app.py → lines 10–25 · 16 lines")
        #expect(readSummary == PCodeReadFileReference(path: "src/app.py", startLine: 10, endLine: 25))

        #expect(PCodeReadFileReference.parse(detail: "path unavailable") == nil)
        #expect(PCodeReadFileReference.parse(detail: "path unavailable → 10 lines") == nil)
        #expect(PCodeReadFileReference.parse(detail: "   ") == nil)
        #expect(PCodeReadFileReference.isReadFileTool("read_file"))
        #expect(PCodeReadFileReference.isReadFileTool("view_file"))
        #expect(!PCodeReadFileReference.isReadFileTool("edit_file"))
        #expect(!PCodeReadFileReference.isReadFileTool("write_file"))

        #expect(PCodeReadFileReference.isWriteFileTool("write_file"))
        #expect(PCodeReadFileReference.isWriteFileTool("write"))
        #expect(PCodeReadFileReference.isWriteFileTool("create"))
        #expect(PCodeReadFileReference.isWriteFileTool("save_file"))
        #expect(!PCodeReadFileReference.isWriteFileTool("read_file"))

        #expect(PCodeReadFileReference.isInspectableFileTool("read_file"))
        #expect(PCodeReadFileReference.isInspectableFileTool("write_file"))
        #expect(PCodeReadFileReference.isInspectableFileTool("edit_file"))
        #expect(!PCodeReadFileReference.isInspectableFileTool("shell"))
    }

    @Test @MainActor func markdownDetectionAndReaderModeToggle() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-files-md-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        #expect(PCodeOpenFileBuffer.isMarkdownPath("README.md"))
        #expect(PCodeOpenFileBuffer.isMarkdownPath("/tmp/notes.MARKDOWN"))
        #expect(PCodeOpenFileBuffer.isMarkdownPath("docs/guide.mdx"))
        #expect(!PCodeOpenFileBuffer.isMarkdownPath("src/app.swift"))

        let mdURL = tempDir.appendingPathComponent("plan.md")
        let swiftURL = tempDir.appendingPathComponent("main.swift")
        try "# Heading\n\nBody text\n".write(to: mdURL, atomically: true, encoding: .utf8)
        try "let x = 1\n".write(to: swiftURL, atomically: true, encoding: .utf8)

        let savedDefault = UserDefaults.standard.object(forKey: PCodeInspectorFilesStore.markdownReaderModeKey)
        defer {
            if let savedDefault {
                UserDefaults.standard.set(savedDefault, forKey: PCodeInspectorFilesStore.markdownReaderModeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PCodeInspectorFilesStore.markdownReaderModeKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: PCodeInspectorFilesStore.markdownReaderModeKey)

        let store = PCodeInspectorFilesStore(sessionDirectory: tempDir.path)
        #expect(store.markdownReaderMode == true)
        store.markdownReaderMode = false
        #expect(UserDefaults.standard.bool(forKey: PCodeInspectorFilesStore.markdownReaderModeKey) == false)

        let reloadedStore = PCodeInspectorFilesStore(sessionDirectory: tempDir.path)
        #expect(reloadedStore.markdownReaderMode == false)

        reloadedStore.markdownReaderMode = true
        #expect(UserDefaults.standard.bool(forKey: PCodeInspectorFilesStore.markdownReaderModeKey) == true)

        let mdBuf = store.openFile(path: "plan.md")
        #expect(mdBuf?.isMarkdown == true)
        let swiftBuf = store.openFile(path: "main.swift")
        #expect(swiftBuf?.isMarkdown == false)
    }

    @Test @MainActor func wrapSourceLinesDefaultsOffAndPersists() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let key = PCodeInspectorFilesStore.wrapSourceLinesKey
        let savedDefault = UserDefaults.standard.object(forKey: key)
        defer {
            if let savedDefault {
                UserDefaults.standard.set(savedDefault, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        UserDefaults.standard.removeObject(forKey: key)

        let store = PCodeInspectorFilesStore(sessionDirectory: tempDir.path)
        #expect(store.wrapSourceLines == false)
        store.wrapSourceLines = true
        #expect(UserDefaults.standard.bool(forKey: key) == true)
        #expect(PCodeInspectorFilesStore(sessionDirectory: tempDir.path).wrapSourceLines == true)
    }

    @Test func inspectorFileLinkTargetPreservesLineRanges() {
        let rangeURL = URL(string: "file:///Users/dev/PCodeComposerView.swift#L540-L555")!
        let target = PCodeExternalEditor.inspectorFileTarget(for: rangeURL, fileExists: { _ in true })
        #expect(target == PCodeExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/PCodeComposerView.swift",
            startLine: 540,
            endLine: 555
        ))

        let singleURL = URL(string: "file:///Users/dev/app.py#L42")!
        let single = PCodeExternalEditor.inspectorFileTarget(for: singleURL, fileExists: { _ in true })
        #expect(single == PCodeExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: 42,
            endLine: 42
        ))

        let plainURL = URL(string: "file:///Users/dev/README.md")!
        let plain = PCodeExternalEditor.inspectorFileTarget(for: plainURL, fileExists: { _ in true })
        #expect(plain == PCodeExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/README.md",
            startLine: nil,
            endLine: nil
        ))

        let colRangeURL = URL(string: "file:///Users/dev/app.py#L10C4-L20C8")!
        let colRange = PCodeExternalEditor.inspectorFileTarget(for: colRangeURL, fileExists: { _ in true })
        #expect(colRange == PCodeExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: 10,
            endLine: 20
        ))

        let reversedURL = URL(string: "file:///Users/dev/app.py#L25-L10")!
        let reversed = PCodeExternalEditor.inspectorFileTarget(for: reversedURL, fileExists: { _ in true })
        #expect(reversed == PCodeExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: 25,
            endLine: 25
        ))

        let zeroURL = URL(string: "file:///Users/dev/app.py#L0-L10")!
        let zero = PCodeExternalEditor.inspectorFileTarget(for: zeroURL, fileExists: { _ in true })
        #expect(zero == PCodeExternalEditor.InspectorFileLinkTarget(
            path: "/Users/dev/app.py",
            startLine: nil,
            endLine: nil
        ))

        let remoteURL = URL(string: "file://evil.com/etc/passwd")!
        #expect(PCodeExternalEditor.inspectorFileTarget(for: remoteURL, fileExists: { _ in true }) == nil)
    }

    @Test func canOpenInInspectorFilesFiltersNonTextDirectoriesAndLargeFiles() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("pcode-can-open-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let textFile = tempDir.appendingPathComponent("notes.md")
        try "# Hello\n".write(to: textFile, atomically: true, encoding: .utf8)
        #expect(PCodeExternalEditor.canOpenInInspectorFiles(atPath: textFile.path) == true)

        let pngFile = tempDir.appendingPathComponent("img.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: pngFile)
        #expect(PCodeExternalEditor.canOpenInInspectorFiles(atPath: pngFile.path) == false)

        #expect(PCodeExternalEditor.canOpenInInspectorFiles(atPath: tempDir.path) == false)
        #expect(PCodeExternalEditor.canOpenInInspectorFiles(atPath: tempDir.appendingPathComponent("missing.txt").path) == false)

        let hugeFile = tempDir.appendingPathComponent("huge.log")
        let overLimit = Int(PCodeInspectorFilesStore.maxEditableFileBytes) + 16
        try Data(repeating: 0x41, count: overLimit).write(to: hugeFile)
        #expect(PCodeExternalEditor.canOpenInInspectorFiles(atPath: hugeFile.path) == false)
    }

    @Test @MainActor func oversizedLineSuppressesWrappingOnlyForThatFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = PCodeInspectorFilesStore(sessionDirectory: file.deletingLastPathComponent().path)
        let previous = store.wrapSourceLines
        defer { store.wrapSourceLines = previous }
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
        #expect(diffs(.changed, .branch, .stream) == ["src/B.swift", "src/A.swift"])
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

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-no-such-language-server")], rootMarkers: [".git"]
        )
        let lsp = PCodeLSPManager(
            sessionDirectory: repo.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in ["PATH": "/nonexistent"] }),
            folderTrust: trust,
            notificationCenter: NotificationCenter()
        )
        defer { lsp.reloadRegistry(PCodeLSPRegistry(servers: [])) }

        let store = PCodeInspectorFilesStore(sessionDirectory: repo.path, lsp: lsp)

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
}
