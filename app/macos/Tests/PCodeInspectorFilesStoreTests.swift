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
        #expect(store.markdownReaderMode == false)
        store.markdownReaderMode = true
        #expect(UserDefaults.standard.bool(forKey: PCodeInspectorFilesStore.markdownReaderModeKey) == true)

        let mdBuf = store.openFile(path: "plan.md")
        #expect(mdBuf?.isMarkdown == true)
        let swiftBuf = store.openFile(path: "main.swift")
        #expect(swiftBuf?.isMarkdown == false)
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
}
