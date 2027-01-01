import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// The Changes card's hover: a file's diff beside the list.
@Suite(.serialized)
@MainActor
struct ChangedFilePeekTests {
    /// A screen in AppKit's y-up coordinates.
    private static let screen = CGRect(x: 0, y: 0, width: 1500, height: 900)

    // MARK: Placement

    @Test func sitsBesideTheListLevelWithItsTop() {
        let list = CGRect(x: 100, y: 600, width: 440, height: 200)
        let side = ChangedFilePlacement.side(list: list, bounds: Self.screen)
        #expect(side == .right)
        for height in [80.0, 480.0] {
            let frame = ChangedFilePlacement.frame(
                size: CGSize(width: 700, height: height), side: side, list: list, bounds: Self.screen)
            #expect(frame.minX == list.maxX + 5)
            #expect(frame.maxY == list.maxY)
        }
    }

    @Test func takesTheOtherSideOrGoesUnderWhereThereIsNoRoom() {
        let right = CGRect(x: 1000, y: 600, width: 440, height: 200)
        #expect(ChangedFilePlacement.side(list: right, bounds: Self.screen) == .left)
        // The edge by the list stays put whatever the width.
        for width in [300.0, 880.0] {
            #expect(ChangedFilePlacement.frame(
                size: CGSize(width: width, height: 100), side: .left, list: right, bounds: Self.screen).maxX == 995)
        }
        let small = CGRect(x: 0, y: 0, width: 900, height: 900)
        let middle = CGRect(x: 230, y: 600, width: 440, height: 200)
        #expect(ChangedFilePlacement.side(list: middle, bounds: small) == .below)
        let room = ChangedFilePlacement.room(on: .below, list: middle, bounds: small)
        let under = ChangedFilePlacement.frame(
            size: CGSize(width: 800, height: room.height), side: .below, list: middle, bounds: small)
        #expect(small.contains(under))
        #expect(!under.intersects(middle))
    }

    @Test func aTallDiffByALowListStaysOnScreen() {
        let list = CGRect(x: 100, y: 50, width: 440, height: 200)
        let frame = ChangedFilePlacement.frame(
            size: CGSize(width: 600, height: 480), side: .right, list: list, bounds: Self.screen)
        #expect(frame.minY == 0)
    }

    // MARK: Timing

    private static let card = CGRect(x: 545, y: 400, width: 600, height: 400)

    /// A hover with file `a`'s diff showing, the pointer on its row at `(300, 700)`, at t = 1.
    private func showingA() -> ChangedFileHover {
        var hover = ChangedFileHover()
        let point = CGPoint(x: 300, y: 700)
        hover.enter("a", now: 0)
        #expect(hover.tick(at: point, now: 0.3, card: nil, side: .right) == .none)
        #expect(hover.tick(at: point, now: 0.4, card: nil, side: .right) == .show("a"))
        hover.didShow("a")
        #expect(hover.tick(at: point, now: 1, card: Self.card, side: .right) == .none)
        return hover
    }

    @Test func goingDownTheListSwitchesFilesWithTheOldOneUpMeanwhile() {
        var hover = showingA()
        hover.exit("a")
        hover.enter("b", now: 1.04)
        #expect(hover.tick(at: CGPoint(x: 300, y: 680), now: 1.08, card: Self.card, side: .right) == .none)
        #expect(hover.shown == "a")
        #expect(hover.tick(at: CGPoint(x: 300, y: 680), now: 1.3, card: Self.card, side: .right) == .show("b"))
    }

    @Test func crossingRowsOnTheWayToTheDiffKeepsIt() {
        var hover = showingA()
        hover.exit("a")
        hover.enter("b", now: 1.04)
        var now = 1.04
        for step in 1...10 {
            now += 0.04
            let point = CGPoint(x: 300 + 24 * CGFloat(step), y: 700 - 12 * CGFloat(step))
            #expect(hover.tick(at: point, now: now, card: Self.card, side: .right) == .none)
        }
        // On the diff it stays for as long as the pointer does.
        hover.exit("b")
        #expect(hover.tick(at: CGPoint(x: 700, y: 500), now: 60, card: Self.card, side: .right) == .none)
        #expect(hover.shown == "a")
    }

    @Test func stoppingOnTheWaySwitchesAndLeavingCloses() {
        var hover = showingA()
        hover.exit("a")
        hover.enter("b", now: 1.04)
        let point = CGPoint(x: 340, y: 680)
        #expect(hover.tick(at: point, now: 1.08, card: Self.card, side: .right) == .none)
        #expect(hover.tick(at: point, now: 1.2, card: Self.card, side: .right) == .none)
        #expect(hover.tick(at: point, now: 1.3, card: Self.card, side: .right) == .show("b"))
        hover.didShow("b")

        hover.exit("b")
        let away = CGPoint(x: 20, y: 100)
        #expect(hover.tick(at: away, now: 2, card: Self.card, side: .right) == .none)
        #expect(hover.tick(at: away, now: 2.3, card: Self.card, side: .right) == .hide)
        hover.didHide()
        #expect(hover.isIdle)
    }

    // MARK: Content

    private static func patch(_ lines: Int) -> String {
        "@@ -1,0 +1,\(lines) @@\n" + (1...lines).map { "+let v\($0) = \($0)" }.joined(separator: "\n")
    }

    @Test func aPatchIsParsedWhenItWasntYetAndCutWhenItIsHuge() throws {
        let unparsed = FileDiff(path: "a.swift", absolutePath: "/w/a.swift", rawPatch: Self.patch(3))
        #expect(try #require(unparsed.forPeek).hunks.flatMap(\.lines).count == 3)
        let huge = try #require(DiffParser.parseFile(Self.patch(5000), path: "a.swift").forPeek)
        #expect(huge.hunks.flatMap(\.lines).count == FileDiff.maxPeekLines)
        #expect(huge.truncated)
        #expect(FileDiff(path: "a.png").forPeek == nil)
        let minified = "@@ -1,0 +1,1 @@\n+" + String(repeating: "x", count: 200_000)
        let line = try #require(DiffParser.parseFile(minified, path: "a.js").forPeek?.hunks.first?.lines.first)
        #expect(line.text.count == FileDiff.maxPeekColumns + 1)
    }

    // MARK: Window

    private static func file(_ name: String) -> SessionResults.ChangedFile {
        .init(id: name, path: name, absolutePath: "/w/\(name)", kind: .modified, added: 1, removed: 0)
    }

    @Test func aRowsWidthIsWhatItsWholePathNeeds() {
        let files: [SessionResults.ChangedFile] = [
            .init(id: "a", path: "a.swift", absolutePath: nil, kind: .added, added: 0, removed: 0),
            .init(id: "b", path: "app/macos/Sources/TranscriptHeightEstimator.swift", absolutePath: nil,
                  kind: .modified, added: 4240, removed: 1290),
        ]
        for file in files {
            let needed = NSHostingView(rootView: ResultFileRow(file: file).fixedSize()).fittingSize.width
            let width = ResultFileRow.width(of: file)
            #expect(width >= needed)
            #expect(width <= needed + 3)
        }
    }

    @Test func theCardIsAsWideAsItsLongestPathUpToALimit() {
        func width(_ files: CGFloat, _ style: NSScroller.Style = .overlay) -> CGFloat {
            WorkDetailsLayout.width(filesWidth: files, scrollerStyle: style)
        }
        #expect(width(0) == WorkDetailsLayout.minWidth)
        #expect(width(600) == 600 + 2 * WorkDetailsLayout.padding)
        #expect(width(600, .legacy) > width(600))
        #expect(width(5000) == WorkDetailsLayout.maxWidth)
    }

    @Test func patchesStillComeWhenTheCardThatAskedFirstCloses() async throws {
        let json: [String: Any] = [
            "version": 1, "root": "/r/w", "main": "/r", "base": "main", "head": "", "uncommitted": false,
            "merged": true, "pushed": true, "unlanded": [], "files": [], "commits": [],
        ]
        let recorded = try JSONDecoder().decode(RecordedChanges.self, from: JSONSerialization.data(withJSONObject: json))
        let diff = try #require(DiffParser.parseFile(Self.patch(3), path: "a", lastModifiedAt: .distantPast))
        var reads = 0
        let patches = ClosedSessionPatches { _ in
            reads += 1
            try? await Task.sleep(for: .milliseconds(50))
            // As Git's reader does, a cancelled one has no answer.
            return Task.isCancelled ? nil : ["/w/a": diff]
        }
        let card = Task { await patches.load(recorded) }
        await Task.yield()
        let slides = Task { await patches.load(recorded) }
        await Task.yield()
        card.cancel()
        await slides.value
        #expect(patches.diff(of: Self.file("a")) != nil)
        #expect(reads == 1)
    }

    @Test func theCardGrowsWithItsFilesToTheWindowsEdge() {
        #expect(WorkDetailsLayout.height(content: 300, room: 800) == 300)
        #expect(WorkDetailsLayout.height(content: 700, room: 800) == 700)
        #expect(WorkDetailsLayout.height(content: 2000, room: 800) == 800)
        // A short window doesn't make it shorter than it has always been.
        #expect(WorkDetailsLayout.height(content: 2000, room: 200) == WorkDetailsLayout.leastMaxHeight)

        let window = CGRect(x: 0, y: 100, width: 1000, height: 800)
        let status = CGRect(x: 300, y: 870, width: 200, height: 20)
        #expect(FloatingPlacement.room(on: .below, anchor: status, gap: 5, bounds: window) == 765)
        #expect(FloatingPlacement.room(on: .above, anchor: status, gap: 5, bounds: window) == 5)
    }

    @Test func showsBesideTheListWithoutTakingTheKeyboardAndGoesWithIt() throws {
        let screen = try #require(NSScreen.main).visibleFrame
        let app = NSWindow(
            contentRect: CGRect(x: screen.minX, y: screen.maxY - 700, width: 1300, height: 700),
            styleMask: [.borderless], backing: .buffered, defer: false)
        app.isReleasedWhenClosed = false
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
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let peek = ChangedFilePeek()
        peek.anchor = anchor
        let onRow = NSPoint(x: list.frame.minX + 200, y: list.frame.maxY - 100)
        peek.pointerLocation = { onRow }
        var linesOfA = 2
        let diffs: (SessionResults.ChangedFile) -> FileDiff? = {
            $0.id == "none" ? nil : DiffParser.parseFile(
                Self.patch($0.id == "a" ? linesOfA : $0.id == "long" ? 900 : 12), path: $0.path, lastModifiedAt: .distantPast)
        }
        func rest(on name: String) {
            peek.hoverChanged(true, file: Self.file(name), theme: theme, diff: diffs)
            peek.tick(now: ProcessInfo.processInfo.systemUptime + 1)
        }

        rest(on: "a")
        let panel = try #require(peek.panel)
        let first = try #require(panel.shownFrame)
        #expect(peek.markedID == "a")
        #expect(panel.parent === list)
        #expect(!panel.canBecomeKey)
        #expect(!first.intersects(list.frame.insetBy(dx: FloatingCard.shadowMargin, dy: FloatingCard.shadowMargin)))

        // The next row has its buttons at once, though the diff is still the first one's.
        peek.hoverChanged(true, file: Self.file("b"), theme: theme, diff: diffs)
        #expect(peek.activeID == "b")
        #expect(peek.markedID == "a")

        // Another file's diff takes its place, from the same corner.
        rest(on: "b")
        let second = try #require(panel.shownFrame)
        #expect(peek.markedID == "b")
        #expect(second.minX == first.minX)
        #expect(second.height > first.height)
        #expect(second.maxY == first.maxY)

        // A long one goes from the list's top to the bottom of the app's window, then scrolls.
        rest(on: "long")
        let long = try #require(panel.shownFrame)
        #expect(app.frame.contains(long))
        #expect(long.maxY == first.maxY)
        #expect(abs(long.minY - app.frame.minY - FloatingCard.screenMargin) <= 1)
        #expect(panel.peek.isScrollable)

        // One without a diff doesn't leave another file's up.
        rest(on: "none")
        #expect(panel.shownFrame == nil)

        rest(on: "a")
        let small = try #require(panel.shownFrame)
        // Edited while it shows.
        linesOfA = 10
        peek.tick(now: ProcessInfo.processInfo.systemUptime + 2)
        #expect(try #require(panel.shownFrame).height > small.height)
        // The list moves (or grows): the diff stays level with it.
        list.setFrame(list.frame.offsetBy(dx: 0, dy: -30), display: false)
        peek.tick(now: ProcessInfo.processInfo.systemUptime + 2)
        #expect(try #require(panel.shownFrame).maxY == small.maxY - 30)
        // Its row goes away under the pointer.
        peek.filesChanged([Self.file("b")])
        #expect(panel.shownFrame == nil)
        #expect(peek.markedID == nil)

        rest(on: "b")
        #expect(panel.shownFrame != nil)
        // A window too small for a readable diff has none, rather than a strip of one.
        let full = app.frame
        app.setFrame(list.frame.insetBy(dx: -10, dy: -10), display: false)
        list.setFrame(list.frame.offsetBy(dx: 1, dy: 0), display: false)
        peek.tick(now: ProcessInfo.processInfo.systemUptime + 1)
        #expect(panel.shownFrame == nil)
        app.setFrame(full, display: false)

        rest(on: "b")
        #expect(panel.shownFrame != nil)
        // The list is closing.
        list.ignoresMouseEvents = true
        peek.tick(now: ProcessInfo.processInfo.systemUptime + 1)
        #expect(panel.shownFrame == nil)
        #expect(!panel.isVisible)
        #expect(peek.markedID == nil)
    }
}
