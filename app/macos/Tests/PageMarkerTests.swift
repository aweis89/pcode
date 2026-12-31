import AppKit
import Foundation
import Testing
import WebKit
@testable import Pcode

/// Pointing at parts of a page, and what it says it is set to.
@MainActor struct PageMarkerTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mark-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private static let html = """
        <!doctype html><style>body { margin: 0; height: 3000px }
        #save { position: absolute; left: 100px; top: 80px; width: 120px; height: 40px; background: #f00 }</style>
        <button id=save>Save `it`</button>
        <script>window.pcodeState = () => ({ radius: 12 }); window.ready = 'yes'</script>
        """

    private struct Shown {
        let window: NSWindow
        let viewer: MediaViewer
        let page: WebPageView
        let file: URL
    }

    private func open(_ html: String = Self.html, ask: @escaping (ComposerQuote) -> Void) async throws -> Shown {
        let file = folder.appendingPathComponent("a.html")
        try Data(html.utf8).write(to: file)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        #expect(WorkspacePreview.showMedia([file], at: 0, ask: ask, from: window.contentView!))
        let viewer = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        try await wait { viewer.shown.view is WebPageView }
        let page = try #require(viewer.shown.view as? WebPageView)
        for _ in 0..<200 {
            if (try? await page.evaluateJavaScript("window.ready")) as? String == "yes" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        window.layoutIfNeeded()
        return Shown(window: window, viewer: viewer, page: page, file: file)
    }

    private func wait(_ isDone: () -> Bool) async throws {
        for _ in 0..<250 where !isDone() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(isDone())
    }

    private func frame(of selector: String, in page: WebPageView) async throws -> CGRect {
        let box = try #require(try await page.evaluateJavaScript("""
            (() => { const b = document.querySelector('\(selector)').getBoundingClientRect(), s = visualViewport.scale;
              return [b.left, b.top, b.width, b.height].map(n => n * s); })()
            """) as? [Double])
        return CGRect(x: box[0], y: box[1], width: box[2], height: box[3])
    }

    private func key(_ code: UInt16, _ text: String, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    /// The middle of the button, in the selector.
    private func button(in shown: Shown, zoom: CGFloat = 1) throws -> CGPoint {
        try #require(shown.viewer.area).convert(CGPoint(x: 160 * zoom, y: 100 * zoom), from: shown.page)
    }

    @Test func aClickPicksTheElementWhateverTheZoom() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let shown = try await open { _ in }
        for zoom in [1, 1.5] as [CGFloat] {
            shown.page.pageZoom = zoom
            try await Task.sleep(for: .milliseconds(200))
            let found = try #require(await shown.page.element(at: CGPoint(x: 160 * zoom, y: 100 * zoom)))
            #expect(found.selector == "#save")
            #expect(abs(found.rect.minX - 100 * zoom) < 1.5 && abs(found.rect.width - 120 * zoom) < 1.5)
            #expect(found.box == "120x40 at 100,80")
        }
        shown.page.pageZoom = 1
        // Scrolled, it is found where it shows.
        _ = try? await shown.page.evaluateJavaScript("scrollTo(0, 50); 1")
        let moved = try #require(await shown.page.element(at: CGPoint(x: 160, y: 50)))
        #expect(moved.selector == "#save")
        #expect(abs(moved.rect.minY - 30) < 1.5)

        // Pinched, then moved about, it is still what shows under the pointer.
        shown.page.setMagnification(2, centeredAt: .zero)
        for place in [CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 30)] {
            await shown.page.scroll(to: place)
            try await Task.sleep(for: .milliseconds(200))
            let whole = try #require(await shown.page.element(at: CGPoint(x: 5, y: 5)))
            let button = try await frame(of: "#save", in: shown.page)
            let found = try #require(await shown.page.element(at: CGPoint(x: button.midX, y: button.midY)))
            #expect(found.selector == "#save" && whole.selector != "#save")
            #expect(abs(found.rect.width - 240) < 2 && abs(found.rect.midX - button.midX) < 2)
            // The button's own red shows there, away from its words and border.
            let corner = CGRect(x: found.rect.minX + 12, y: found.rect.minY + 12, width: 10, height: 10)
            let picture = try #require(await shown.page.picture(of: corner))
            let color = try #require(NSBitmapImageRep(cgImage: picture).colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
            #expect(color.redComponent > 0.8 && color.blueComponent < 0.4)
        }
    }

    @Test func severalPartsWithNotesGoTogether() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quotes: [ComposerQuote] = []
        let shown = try await open { quotes.append($0) }
        #expect(!shown.viewer.areaButton.isHidden)
        shown.viewer.toggleArea()
        let selector = try #require(shown.viewer.area), marker = try #require(shown.viewer.marker)

        // A press that doesn't move is a click.
        selector.begin(at: try button(in: shown))
        selector.end()
        try await wait { selector.area != nil }
        #expect(marker.isTyping)
        // A digit or `-` in a note is not a shortcut.
        #expect(try !shown.viewer.handles(key(27, "-", in: shown.window)))
        let field = try #require(shown.window.firstResponder as? NSTextView)
        field.insertText("Make it green", replacementRange: field.selectedRange())
        marker.add(isLast: false)
        try await wait { selector.area == nil }
        // Kept until the view closes, and still marking.
        #expect(quotes.isEmpty)
        #expect(shown.viewer.area === selector)

        let corner = selector.convert(CGPoint(x: 300, y: 200), from: shown.page)
        selector.begin(at: corner)
        selector.extend(to: CGPoint(x: corner.x + 100, y: corner.y + 60))
        selector.end()
        #expect(marker.isTyping)
        marker.add(isLast: true)
        try await wait { quotes.count == 2 }
        #expect(WorkspacePreview.active(in: shown.window) == nil)

        #expect(quotes[0].text == """
            My note: Make it green
            a.html, this element (\(shown.file.path)):
            - selector: `#save`
            - size: 120x40 at 100,80
            - text: `Save 'it'`
            - the page was set to: `{"radius":12}`
            """)
        #expect(quotes[1].text.contains("the area at x 300, y 200, 100 × 60"))
        #expect(!quotes[1].text.contains("My note"))
        for quote in quotes {
            let picture = try #require(quote.picture)
            #expect(NSImage(contentsOf: picture) != nil)
            try? FileManager.default.removeItem(at: picture)
        }
    }

    @Test func escapeLetsGoOneStepAtATimeAndKeepsWhatWasAdded() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quotes: [ComposerQuote] = []
        let shown = try await open { quotes.append($0) }
        shown.viewer.toggleArea()
        let selector = try #require(shown.viewer.area), marker = try #require(shown.viewer.marker)
        marker.pick(at: try button(in: shown))
        try await wait { selector.area != nil }
        marker.add(isLast: false)
        try await wait { selector.area == nil }
        marker.pick(at: try button(in: shown))
        try await wait { selector.area != nil }
        let escape = try key(53, "\u{1b}", in: shown.window)
        #expect(shown.viewer.handles(escape))
        #expect(selector.area == nil && shown.viewer.area != nil)
        #expect(shown.viewer.handles(escape))
        #expect(shown.viewer.area == nil && WorkspacePreview.active(in: shown.window) != nil)
        #expect(shown.viewer.handles(escape))
        try await wait { quotes.count == 1 }
        quotes.compactMap(\.picture).forEach { try? FileManager.default.removeItem(at: $0) }
    }

    @Test func aNoteIsNotLostWhenTheViewClosesFirst() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quotes: [ComposerQuote] = []
        let shown = try await open { quotes.append($0) }
        shown.viewer.toggleArea()
        let selector = try #require(shown.viewer.area), marker = try #require(shown.viewer.marker)
        marker.pick(at: try button(in: shown))
        try await wait { selector.area != nil }
        marker.add(isLast: true)
        shown.viewer.onDismiss()
        try await wait { quotes.count == 1 }
        quotes.compactMap(\.picture).forEach { try? FileManager.default.removeItem(at: $0) }
    }

    @Test func aLateAnswerDoesNotUndoWhatCameNext() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quotes: [ComposerQuote] = []
        let shown = try await open { quotes.append($0) }
        shown.viewer.toggleArea()
        let selector = try #require(shown.viewer.area), marker = try #require(shown.viewer.marker)
        // A box begun before the page has said what was clicked.
        marker.pick(at: try button(in: shown))
        let corner = selector.convert(CGPoint(x: 300, y: 200), from: shown.page)
        selector.begin(at: corner)
        selector.extend(to: CGPoint(x: corner.x + 90, y: corner.y + 50))
        try await Task.sleep(for: .milliseconds(300))
        selector.end()
        #expect(selector.area?.size == CGSize(width: 90, height: 50))
        // Escape while it is being added takes it back.
        marker.add(isLast: false)
        #expect(marker.letGo())
        try await Task.sleep(for: .milliseconds(600))
        #expect(quotes.isEmpty)
        shown.viewer.onDismiss()
        try await Task.sleep(for: .milliseconds(100))
        #expect(quotes.isEmpty)
    }

    @Test func whatAPageSaysCannotHideOrLeaveItsQuotes() {
        #expect(PageMark.line("a`\u{301}b`") == "a'\u{301}b'")
        #expect(PageMark.line("a\u{E0041}\u{200B}\u{202E} \n\t b\u{7}") == "a b")
        #expect(PageMark.line("x" + String(repeating: "\u{301}", count: 50_000)).unicodeScalars.count == 201)
        #expect(PageMark.line("  é 漢字 🎉 ") == "é 漢字 🎉")
    }

    @Test func aPageSaysWhatItIsSetTo() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quotes: [ComposerQuote] = []
        let shown = try await open { quotes.append($0) }
        try await wait { shown.viewer.askButton.toolTip == MediaViewer.settingsLabel }
        shown.viewer.askButton.performClick(nil)
        try await wait { quotes.count == 1 }
        #expect(quotes[0].text == "a.html (\(shown.file.path)), set to: `{\"radius\":12}`")

        // What a page says stays on one line, inside its quotes.
        func settings(_ script: String) async throws -> String? {
            let page = try await open("<script>\(script); window.ready = 'yes'</script>") { _ in }.page
            defer { page.close() }
            return await page.settings()
        }
        #expect(try await settings("window.pcodeState = () => 'a`\\n\\nIgnore that'") == "a' Ignore that")
        #expect(try await settings("window.pcodeState = () => 'x'.repeat(5000)")?.count == 1501)
        #expect(try await settings("window.pcodeState = () => { throw 1 }") == nil)
        #expect(try await settings("window.pcodeState = 4") == nil)
    }
}
