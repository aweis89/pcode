import AppKit
import Testing
@testable import Pcode

@MainActor
struct SlideSwipeTests {
    /// Sends moves 10 ms apart between a beginning and an end, and returns what came of each.
    private func send(
        _ moves: [(CGFloat, CGFloat)], to swipe: inout SlideSwipe, canStep: Bool = true,
        end: NSEvent.Phase = .ended, pause: TimeInterval = 0
    ) -> [SlideSwipe.Action] {
        var time: TimeInterval = 1
        var actions = [swipe.step(phase: .began, momentum: [], dx: 0, dy: 0, at: time) { canStep }]
        for (dx, dy) in moves {
            time += 0.01
            actions.append(swipe.step(phase: .changed, momentum: [], dx: dx, dy: dy, at: time) { canStep })
        }
        actions.append(swipe.step(phase: end, momentum: [], dx: 0, dy: 0, at: time + pause) { canStep })
        return actions
    }

    private func glide(_ swipe: inout SlideSwipe) -> SlideSwipe.Action {
        swipe.step(phase: [], momentum: .changed, dx: -30, dy: 0, at: 2) { true }
    }

    @Test func sidewaysMovesTheSlideAndStepsOnceItIsFarEnough() {
        var swipe = SlideSwipe()
        #expect(send(Array(repeating: (-8, 0), count: 8), to: &swipe)
            == [.hold] + (1...8).map { .drag(CGFloat($0) * -8) } + [.finish(1)])
        // The glide after it is neither another step nor a scroll of the new slide.
        #expect(glide(&swipe) == .swallow)
        #expect(send(Array(repeating: (8, 1), count: 8), to: &swipe).last == .finish(-1))
    }

    @Test func aShortSwipeSettlesBackUnlessItIsAFlick() {
        var swipe = SlideSwipe()
        #expect(send([(-8, 0), (-8, 0), (-8, 0)], to: &swipe).last == .finish(0))
        #expect(send([(-8, 0), (-8, 0), (-14, 0)], to: &swipe).last == .finish(1))
        // Held still before letting go, it was no flick.
        #expect(send([(-8, 0), (-8, 0), (-14, 0)], to: &swipe, pause: 0.3).last == .finish(0))
        // Far enough, then flicked back.
        #expect(send([(-50, 0), (-50, 0), (14, 0)], to: &swipe).last == .finish(0))
        #expect(send([(-50, 0), (-50, 0)], to: &swipe, end: .cancelled).last == .finish(0))
    }

    @Test func scrollingUpAndDownGoesToWhatIsUnderIt() {
        var swipe = SlideSwipe()
        // What was held goes with the event that decides, and the rest follows untouched.
        #expect(send([(0, -2), (-1, -6), (-40, -6)], to: &swipe) == [.hold, .hold, .release, .pass, .pass])
        #expect(glide(&swipe) == .pass)
    }

    @Test func aGestureThatBeganElsewhereOrAWheelIsLeftAlone() {
        var swipe = SlideSwipe()
        #expect(send([(-50, 0), (-50, 0)], to: &swipe, canStep: false) == [.pass, .pass, .pass, .pass])
        #expect(swipe.step(phase: [], momentum: [], dx: -50, dy: 0, at: 3) { true } == .pass)
        // Fingers that rest and lift without moving leave nothing held.
        #expect(send([], to: &swipe) == [.hold, .release])
    }

    @Test func changedFilesGoOneAtATimeAroundTheList() throws {
        let files = ["a.swift", "b.bin", "c.swift"].map {
            SessionResults.ChangedFile(id: $0, path: $0, absolutePath: nil, kind: .modified, added: 1, removed: 0)
        }
        var opened: [String] = []
        var lines = 2
        let viewer = ChangedFilesViewer(
            files: files, index: 0, theme: .make(background: .black, foreground: .white),
            source: .init(
                diff: { file in
                    guard file.id != "b.bin" else { return nil }
                    let patch = "@@ -1,0 +1,\(lines) @@\n" + String(repeating: "+let x = 1\n", count: lines)
                    return DiffParser.parseFile(patch, path: file.path, lastModifiedAt: .distantPast)
                },
                load: nil, openInInspector: { opened.append($0.id) }))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView?.superview)
        WorkspacePreview.show(viewer, in: root)
        #expect(WorkspacePreview.active(in: window) != nil)
        #expect(window.firstResponder === viewer)
        viewer.layoutSubtreeIfNeeded()
        let short = viewer.card.frame
        #expect(viewer.card.accessibilityValue() as? String == "Added: let x = 1\nAdded: let x = 1")
        #expect(short.height > 0)
        #expect(viewer.bounds.contains(short))

        // A file without lines says so rather than keeping the last one's.
        viewer.step(1)
        #expect(viewer.index == 1)
        #expect(viewer.card.isHidden)
        lines = 400
        viewer.step(1)
        #expect(viewer.shownDiff?.path == "c.swift")
        #expect(!viewer.card.isHidden)
        // A long diff starts in the same place, as wide, and ends inside the window.
        #expect(viewer.card.frame.origin == short.origin)
        #expect(viewer.card.frame.width == short.width)
        #expect(viewer.card.frame.maxY <= viewer.bounds.maxY)
        #expect(viewer.card.isScrollable)
        viewer.step(1)
        #expect(viewer.index == 0)
        viewer.step(-1)
        #expect(viewer.index == 2)

        viewer.onDismiss()
        #expect(WorkspacePreview.active(in: window) == nil)
        #expect(opened.isEmpty)
    }
}
