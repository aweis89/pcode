import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// Opening a file at a line brings that line into view in the real editor, which a link in
/// the transcript leaves without keyboard focus.
@Suite(.serialized)
@MainActor
final class SourceJumpTests {
    private let directory: URL
    private let store: InspectorFilesStore
    private let window: NSWindow
    private let savedReaderMode = UserDefaults.standard.object(forKey: InspectorFilesStore.markdownReaderModeKey)

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-source-jump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt", "notes.md"] {
            try Self.text(lines: 600).write(
                to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        store = InspectorFilesStore(sessionDirectory: directory.path)
        store.markdownReaderMode = true
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SourceViewer(
            state: InspectorState(),
            store: store,
            actions: InspectorActions(),
            typography: TypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false),
            codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
            surfaceBackground: .black,
            foregroundColor: .white
        ).frame(width: 600, height: 400))
        window.orderBack(nil)
    }

    /// Not `deinit`, which may run off the main thread.
    private func close() {
        window.close()
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.set(savedReaderMode, forKey: InspectorFilesStore.markdownReaderModeKey)
    }

    private static func text(lines: Int) -> String {
        (1...lines).map { "line \($0)" }.joined(separator: "\n")
    }

    private var editor: NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               String(describing: type(of: document)).contains("TextView") {
                return scroll
            }
            return view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    /// The lines on screen. Every line is as tall as the next, as none wrap.
    private func visibleLines(of total: Int = 600) -> ClosedRange<Int>? {
        guard let editor, let document = editor.documentView, document.frame.height > 1000 else { return nil }
        let lineHeight = document.frame.height / CGFloat(total)
        let visible = editor.contentView.bounds
        return Int(max(0, visible.minY) / lineHeight) + 1...Int(visible.maxY / lineHeight) + 1
    }

    /// Waits for `line` to show, then checks it is still there once everything has settled.
    private func shows(_ line: Int, of total: Int = 600) async throws -> Bool {
        let deadline = Date().addingTimeInterval(4)
        while visibleLines(of: total)?.contains(line) != true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(300))
        return visibleLines(of: total)?.contains(line) == true
    }

    @Test func aFileOpensAtItsLine() async throws {
        defer { close() }
        store.openFile(path: "a.txt", line: 300)
        #expect(try await shows(300), "\(String(describing: visibleLines()))")
    }

    @Test func anOpenFileMovesToEachNewLine() async throws {
        defer { close() }
        store.openFile(path: "a.txt")
        #expect(try await shows(1))
        for line in [300, 20, 590] {
            store.openFile(path: "a.txt", line: line)
            #expect(try await shows(line), "\(line): \(String(describing: visibleLines()))")
        }
    }

    @Test func aRangeShowsItsFirstLine() async throws {
        defer { close() }
        store.openFile(path: "a.txt", line: 200, endLine: 400)
        #expect(try await shows(200), "\(String(describing: visibleLines()))")
    }

    @Test func switchingFilesJumpsInTheNewOneAndKeepsTheOldPlace() async throws {
        defer { close() }
        store.openFile(path: "a.txt", line: 300)
        #expect(try await shows(300))
        store.openFile(path: "b.txt", line: 500)
        #expect(try await shows(500), "\(String(describing: visibleLines()))")

        // Scrolled away from its line, a file is where the reader left it when they come back.
        let scroll = try #require(editor)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(try await shows(1))
        store.selectFile(path: directory.appendingPathComponent("a.txt").path)
        #expect(try await shows(300), "\(String(describing: visibleLines()))")
        store.selectFile(path: directory.appendingPathComponent("b.txt").path)
        #expect(try await shows(1), "\(String(describing: visibleLines()))")
    }

    @Test func aFileThatChangedSinceItWasOpenedStillJumps() async throws {
        defer { close() }
        store.openFile(path: "a.txt")
        #expect(try await shows(1))
        store.openFile(path: "b.txt")
        try await Task.sleep(for: .milliseconds(200))
        try Self.text(lines: 800).write(
            to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        store.openFile(path: "a.txt", line: 700)
        #expect(try await shows(700, of: 800), "\(String(describing: visibleLines(of: 800)))")
    }

    @Test func aLineInMarkdownOpensItsSource() async throws {
        defer { close() }
        store.openFile(path: "notes.md", line: 300)
        #expect(try await shows(300), "\(String(describing: visibleLines()))")
        // Only this time: the reader is still how Markdown opens.
        #expect(store.markdownReaderMode)
        #expect(!store.showsMarkdownReader)
        store.openFile(path: "notes.md")
        #expect(store.showsMarkdownReader)
    }

    @Test func goingBackKeepsTheReadersPlaceUnlessTheLineMoved() async throws {
        defer { close() }
        store.openFile(path: "a.txt", line: 300)
        #expect(try await shows(300))
        let scroll = try #require(editor)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(try await shows(1))
        store.openFile(path: "b.txt", line: 500)
        #expect(try await shows(500))
        store.restoreFile(path: "a.txt", lines: 300...300, asReader: false)
        #expect(try await shows(1), "\(String(describing: visibleLines()))")

        store.openFile(path: "a.txt", line: 590)
        #expect(try await shows(590))
        store.restoreFile(path: "a.txt", lines: 300...300, asReader: false)
        #expect(try await shows(300), "\(String(describing: visibleLines()))")
    }

    @Test func goingBackToMarkdownKeepsItsView() {
        defer { close() }
        store.openFile(path: "notes.md", line: 300)
        store.openFile(path: "a.txt")
        store.restoreFile(path: "notes.md", lines: 300...300, asReader: true)
        #expect(store.showsMarkdownReader)
        store.openFile(path: "a.txt")
        store.restoreFile(path: "notes.md", lines: 300...300, asReader: false)
        #expect(!store.showsMarkdownReader)
    }

    @Test func choosingTheReaderLeavesTheSourceOfAMarkdownLine() {
        defer { close() }
        store.openFile(path: "notes.md", line: 300)
        store.markdownReaderMode = true
        #expect(store.showsMarkdownReader)
    }
}
