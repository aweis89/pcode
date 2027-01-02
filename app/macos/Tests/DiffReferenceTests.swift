import AppKit
import Testing

@testable import Pcode

/// Picking lines in the diffs that float: an edit's hover card, a changed file's and the slides.
@MainActor struct DiffReferenceTests {
    private let theme = TranscriptTheme.make(background: .black, foreground: .white)

    private static func patch(_ lines: Int) -> String {
        "@@ -9,2 +9,\(lines + 1) @@\n let a = 1\n-let old = 0\n"
            + (1...lines).map { "+let b\($0) = 2\n" }.joined()
    }

    private func diff(_ lines: Int = 2, path: String = "a.swift") -> FileDiff {
        DiffParser.parseFile(Self.patch(lines), path: path, lastModifiedAt: .distantPast)
    }

    private func window(_ size: CGSize = CGSize(width: 900, height: 600)) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Press the line numbered `number`, through the card's own hit testing.
    private func click(_ number: Int, in card: RowPeekView, shift: Bool = false) throws {
        let document = try #require(card.diffScrollView?.diffDocumentView)
        let row = try #require(document.snapshot.rows.firstIndex {
            if case .unifiedLine(let payload) = $0 { payload.line.newLineNumber == number } else { false }
        })
        let point = document.convert(CGPoint(x: 80, y: document.snapshot.yOffsets[row] + 4), to: nil)
        let parent = try #require(card.superview)
        let hit = try #require(card.hitTest(parent.convert(point, from: nil)))
        hit.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: shift ? .shift : [], timestamp: 0,
            windowNumber: card.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }

    private func key(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    @Test func clicksPickALineARangeAndLetGo() throws {
        let lines = try #require(diff(4).hunks.first).lines
        var picker = DiffLinePicker()
        picker.click(lines[2], in: "a", extends: false)
        picker.click(lines[4], in: "a", extends: true)
        #expect(picker.selection == DiffSelection(path: "a", startLine: 10, endLine: 12))
        // From the line first clicked, whichever way.
        picker.click(lines[0], in: "a", extends: true)
        #expect(picker.selection == DiffSelection(path: "a", startLine: 9, endLine: 10))
        // Nothing to extend in another file.
        picker.click(lines[3], in: "b", extends: true)
        #expect(picker.selection == DiffSelection(path: "b", startLine: 11, endLine: 11))
        picker.click(lines[3], in: "b", extends: false)
        #expect(picker.selection == nil)
    }

    @Test func linesOfAnOlderEditAreFoundWhereTheyAreNow() {
        // `a`, `b1`, `b2` at 9 to 11.
        let old = diff()
        func place(_ lines: ClosedRange<Int>, _ text: String) -> ClosedRange<Int>? {
            DiffSelection(path: "a.swift", startLine: lines.lowerBound, endLine: lines.upperBound).place(from: old, in: text)
        }
        let pad = String(repeating: "pad\n", count: 8)
        let code = "let a = 1\nlet b1 = 2\nlet b2 = 2\n"
        #expect(place(10...11, pad + code) == 10...11)
        #expect(place(10...11, "new\nnew\n" + pad + code) == 12...13)
        // The lines around changed: the picked ones are enough if there is one of them.
        #expect(place(11...11, "let b2 = 2\n") == 1...1)
        #expect(place(11...11, "let b2 = 2\nlet b2 = 2\n") == nil)
        #expect(place(10...10, "gone\n") == nil)
        #expect(place(10...10, "") == nil)
    }

    @Test func picksStayOnlyWhileTheyAreTheSameLines() throws {
        let card = RowPeekView()
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        host.addSubview(card)
        card.onReference = { _, _ in }
        func lay(_ diff: FileDiff) {
            card.frame.size = card.configure(
                diff: diff, keepsScroll: true, maxWidth: 700, maxHeight: 500,
                typography: Typography.shared.snapshot, theme: theme)
        }
        lay(diff(2))
        try click(10, in: card)
        // More after them.
        lay(diff(4))
        #expect(card.selection != nil)
        // One more before them.
        let moved = DiffParser.parseFile(
            "@@ -9,2 +9,4 @@\n let a = 1\n-let old = 0\n+let new = 1\n+let b1 = 2\n+let b2 = 2\n", path: "a.swift",
            lastModifiedAt: .distantPast)
        lay(moved)
        #expect(card.selection == nil)
    }

    @Test func aCardWithNowhereToReferenceStaysOutOfTheWay() {
        let card = RowPeekView()
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        host.addSubview(card)
        func lay(keepsScroll: Bool = false) {
            card.frame.size = card.configure(
                diff: diff(), keepsScroll: keepsScroll, maxWidth: 700, maxHeight: 500,
                typography: Typography.shared.snapshot, theme: theme)
        }
        lay()
        #expect(!card.takesPointer)
        #expect(card.hitTest(CGPoint(x: 80, y: 10)) == nil)
        card.onReference = { _, _ in }
        #expect(card.takesPointer)
        #expect(card.hitTest(CGPoint(x: 80, y: 10)) != nil)
    }

    @Test func slidesReferenceTheLinesPickedAndClose() throws {
        let files = ["a.swift", "b.swift"].map {
            SessionResults.ChangedFile(id: $0, path: $0, absolutePath: nil, kind: .modified, added: 2, removed: 1)
        }
        var referenced: [(LineReference, LineSnippet?)] = []
        let viewer = ChangedFilesViewer(
            files: files, index: 0, theme: theme,
            source: .init(diff: { diff(path: $0.path) }, reference: { referenced.append(($0, $1)) }))
        let window = window()
        defer { window.close() }
        WorkspacePreview.show(viewer, in: try #require(window.contentView?.superview))
        viewer.layoutSubtreeIfNeeded()
        let before = viewer.card.frame

        try click(10, in: viewer.card)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.card.selection == DiffSelection(path: "a.swift", startLine: 10, endLine: 10))
        // Room for the bar under the lines, which stay where they are; the keys stay the slides'.
        #expect(viewer.card.frame.height > before.height)
        #expect(viewer.card.frame.origin == before.origin)
        #expect(window.firstResponder === viewer)

        // Escape is the lines' while there are some, and only then the slides'.
        let escape = try key("\u{1b}", 53, [], in: window)
        #expect(viewer.card.takesKey(escape))
        viewer.card.clearSelection()
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.card.frame == before)
        #expect(!viewer.card.takesKey(escape))

        // Another file starts with none.
        try click(10, in: viewer.card)
        viewer.step(1)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.card.selection == nil)

        try click(10, in: viewer.card)
        try click(11, in: viewer.card, shift: true)
        NSApp.sendEvent(try key("l", 37, .command, in: window))
        #expect(referenced.map(\.0) == [LineReference(path: "b.swift", lines: 10...11)])
        #expect(referenced.first?.1?.rows.contains { $0.kind == .deleted && $0.isReferenced } == true)
        #expect(WorkspacePreview.active(in: window) == nil)
    }

    @Test func aFilesCardStaysWhileLinesArePicked() throws {
        let screen = try #require(NSScreen.main).visibleFrame
        let app = window(CGSize(width: 1300, height: 700))
        app.setFrameOrigin(CGPoint(x: screen.minX, y: screen.maxY - 700))
        app.orderFront(nil)
        let list = FloatingPanel()
        let anchor = NSView()
        list.contentView = anchor
        list.setFrame(CGRect(x: screen.minX + 20, y: screen.maxY - 260, width: 488, height: 248), display: false)
        app.addChildWindow(list, ordered: .above)
        list.orderFront(nil)
        defer {
            app.removeChildWindow(list)
            list.orderOut(nil)
            app.orderOut(nil)
        }
        let peek = ChangedFilePeek()
        defer { peek.close() }
        peek.anchor = anchor
        var pointer = NSPoint(x: list.frame.minX + 200, y: list.frame.maxY - 100)
        peek.pointerLocation = { pointer }
        var referenced: [LineReference] = []
        let file = SessionResults.ChangedFile(
            id: "a", path: "a.swift", absolutePath: nil, kind: .modified, added: 2, removed: 1)
        let now = ProcessInfo.processInfo.systemUptime
        peek.hoverChanged(true, file: file, theme: theme, diff: { diff(path: $0.path) }) { lines, _ in referenced.append(lines) }
        peek.tick(now: now + 1)
        let panel = try #require(peek.panel)
        let before = try #require(panel.shownFrame)

        try click(10, in: panel.peek)
        let picked = try #require(panel.shownFrame)
        #expect(picked.maxY == before.maxY && picked.height > before.height)
        // The pointer leaves the row and the card.
        peek.hoverChanged(false, file: file, theme: theme, diff: { diff(path: $0.path) })
        pointer = NSPoint(x: app.frame.maxX - 2, y: app.frame.minY + 2)
        peek.tick(now: now + 2)
        peek.tick(now: now + 3)
        #expect(panel.shownFrame != nil)
        NSApp.sendEvent(try key("l", 37, .command, in: list))
        #expect(referenced == [LineReference(path: "a.swift", lines: 10...10)])
        peek.tick(now: now + 4)
        peek.tick(now: now + 5)
        #expect(panel.shownFrame == nil)
    }
}
