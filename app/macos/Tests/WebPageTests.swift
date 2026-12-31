import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import Pcode

/// HTML files an agent made, in answers and the large view.
@MainActor struct WebPageTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("page-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func write(_ name: String, _ html: String) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try Data(html.utf8).write(to: file)
        return file
    }

    /// Ask a page until it has an answer.
    private func answer(_ script: String, from page: WKWebView) async throws -> String {
        for _ in 0..<200 {
            if let answer = try? await page.evaluateJavaScript(script) as? String { return answer }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("The page never answered \(script)")
        return ""
    }

    private func color(of picture: CGImage) throws -> NSColor {
        let bitmap = NSBitmapImageRep(cgImage: picture)
        return try #require(bitmap.colorAt(x: picture.width / 2, y: picture.height / 2)?.usingColorSpace(.sRGB))
    }

    @Test func aPageRunsItsScriptsButReachesNothingElse() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = WebPageView(Data("""
            <!doctype html><meta charset="utf-8"><title>é</title><body><script>
            const refused = [], tries = ['https://example.com/a', 'http://127.0.0.1:9/', 'file:///etc/hosts'];
            document.addEventListener('securitypolicyviolation', e => {
                refused.push(e.effectiveDirective);
                if (refused.length === tries.length + 2) window.refused = refused.sort().join(' ');
            });
            tries.forEach(url => fetch(url).catch(() => {}));
            new Image().src = 'https://example.com/leak.png';
            const script = document.createElement('script');
            script.src = 'https://example.com/a.js';
            document.head.append(script);
            const frame = document.createElement('iframe');
            document.body.append(frame);
            window.facts = [document.title, document.compatMode, typeof RTCPeerConnection,
                typeof frame.contentWindow.RTCPeerConnection].join(' ');
            </script>
            """.utf8))
        #expect(try await answer("window.refused", from: page)
            == "connect-src connect-src connect-src img-src script-src-elem")
        #expect(try await answer("window.facts", from: page) == "é CSS1Compat undefined undefined")
        // It can't leave by moving on, either.
        _ = try? await page.evaluateJavaScript("location.href = 'https://example.com/?all-of-it'; 1")
        try await Task.sleep(for: .milliseconds(300))
        #expect(page.url?.scheme == "pcode-page")
        page.close()
    }

    /// The policy lets a page connect ahead of time to any host, whose name can carry text.
    @Test func aPageCannotConnectAhead() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        var connections = 0
        listener.newConnectionHandler = { connection in
            connection.cancel()
            MainActor.assumeIsolated { connections += 1 }
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let port = try #require(listener.port).rawValue
        let html = """
            <link rel=preconnect href="http://127.0.0.1:\(port)/"><script>
            const link = document.createElement('link');
            link.rel = 'preconnect';
            link.href = 'http://127.0.0.1:\(port)/';
            document.head.append(link);
            window.ready = 'yes';
            </script>
            """
        // Without the rules it does connect, so this would notice.
        let open = WKWebView()
        open.loadHTMLString(html, baseURL: nil)
        #expect(try await answer("window.ready", from: open) == "yes")
        for _ in 0..<100 where connections == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(connections > 0)
        open.stopLoading()
        try await Task.sleep(for: .milliseconds(500))

        connections = 0
        let page = WebPageView(Data(html.utf8))
        #expect(try await answer("window.ready", from: page) == "yes")
        try await Task.sleep(for: .seconds(1))
        #expect(connections == 0)
        page.close()
    }

    @Test func librariesLoadOnlyFromTheirCDNs() {
        for host in WebPage.libraryHosts {
            #expect(WebPage.policy.contains("https://\(host)"))
        }
        #expect(WebPage.policy.hasPrefix("default-src 'none'"))
        #expect(!WebPage.policy.contains("*"))
    }

    /// Drawn with its scripts, which a chart needs.
    @Test func thePictureShowsWhatScriptsDrew() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("a.html", "<body><script>document.body.style.background = 'rgb(255, 0, 0)'</script>")
        let store = WebPage.PictureStore(folder.appendingPathComponent("kept"))
        let picture = try #require(await Task.detached { WebPage.picture(of: file, store: store) }.value)
        #expect(CGFloat(picture.width) / CGFloat(picture.height) == WebPage.size.width / WebPage.size.height)
        let drawn = try color(of: picture)
        #expect(drawn.redComponent > 0.9 && drawn.greenComponent < 0.2)
    }

    @Test func aPictureIsKeptUntilTheFileChanges() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("a.html", "one")
        let store = WebPage.PictureStore(folder.appendingPathComponent("kept"))
        let context = try #require(CGContext(
            data: nil, width: 8, height: 5, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let name = try #require(store.name(of: file, look: "dark"))
        store.keep(try #require(context.makeImage()), named: name)
        #expect(store.picture(named: name)?.width == 8)
        #expect(store.name(of: file, look: "light") != name)
        _ = try write("a.html", "another")
        #expect(store.name(of: file, look: "dark") != name)
    }

    @Test func aPageHasItsSizeBeforeItIsDrawn() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [try write("a.html", "<p>a"), try write("b.HTM", "<p>b"), folder.appendingPathComponent("gone.html")]
        #expect(MarkdownImage.Previews()(files, row: "r").map(\.extent) == [
            .size(WebPage.size), .size(WebPage.size), .unavailable,
        ])
        // A click works while the picture is still being made.
        let button = MarkdownImageButton(preview: .init(file: files[0], extent: .size(WebPage.size)))
        #expect(button.isShowing && button.isEnabled)
        #expect(button.clickName == "Open a.html")
    }

    @Test func aPageCanNameItsOwnSize() async throws {
        func size(_ html: String) -> CGSize? { WebPage.namedSize(in: Data(html.utf8)) }
        let phone = CGSize(width: 390, height: 844)
        #expect(size("<meta charset=utf-8><meta name=\"viewport\" content=\"width=390, height=844\">") == phone)
        #expect(size("<META content='width=390,height=844,initial-scale=1' name='viewport'/>") == phone)
        // What nearly every page has says nothing about its size.
        #expect(size("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">") == nil)
        #expect(size("<meta name=\"viewport\" content=\"width=390\">") == nil)
        #expect(size("<meta name=\"viewport\" content=\"width=9, height=99999\">") == nil)
        #expect(size("<meta name=\"viewport\" content=\"max-width=390, min-height=844\">") == nil)
        #expect(size("<meta name=\"description\" content=\"width=390, height=844\">") == nil)
        #expect(size("<meta name=\"viewport-x\" content=\"width=390, height=844\">") == nil)
        #expect(size("<!-- <meta name=\"viewport\" content=\"width=390, height=844\"> --><p>a") == nil)
        #expect(size("<meta name=\"viewport\" content=\"width=390.5, height=844\">") == nil)

        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("phone.html", "<meta name=viewport content='width=390, height=844'><body style='background:#f00'>")
        #expect(MarkdownImage.Previews()([file], row: "r").map(\.extent) == [.size(phone)])
        let store = WebPage.PictureStore(folder.appendingPathComponent("kept"))
        let picture = try #require(await Task.detached { WebPage.picture(of: file, store: store) }.value)
        #expect(abs(CGFloat(picture.width) / CGFloat(picture.height) - 390.0 / 844) < 0.01)
    }

    @Test func aLinkToALineIsToTheSource() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("a.html", "<p>a")
        func link(_ end: String) throws -> URL { try #require(URL(string: file.absoluteString + end)) }
        #expect(WebPage.linked(by: file)?.path == file.path)
        #expect(WebPage.linked(by: try link("#results"))?.path == file.path)
        #expect(WebPage.linked(by: try link("#L4")) == nil)
        #expect(WebPage.linked(by: try link(":4")) == nil)
        #expect(WebPage.linked(by: try write("a.txt", "a")) == nil)
        #expect(WebPage.linked(by: try #require(URL(string: "https://example.com/a.html"))) == nil)
    }

    @Test func onlyAFileGitTracksIsSource() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let tracked = try write("index.html", "<p>a"), made = try write("review.html", "<p>b")
        #expect(!WebPage.isTracked(tracked))
        #expect(ForkWorkspaceProbe.runGit(["init", "-q"], in: folder.path).status == 0)
        #expect(ForkWorkspaceProbe.runGit(["add", "index.html"], in: folder.path).status == 0)
        #expect(WebPage.isTracked(tracked))
        #expect(!WebPage.isTracked(made))
    }

    @Test func comparedPagesOpenWorkingOneAtATime() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [try write("a.html", "<script>window.ready = 'a'</script>"), try write("b.html", "<script>window.ready = 'b'</script>")]
        let spec = try #require(ComparisonSpec(lines: ["Option A: \(files[0].path) | Dense", "Option B: \(files[1].path)"]))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let view = ComparisonView(spec)
        try #require(window.contentView).addSubview(view)
        view.selectSlide(1)
        view.openLarge()
        let viewer = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        #expect(viewer.shown.file.path == files[1].path)
        #expect(viewer.filmstrip != nil)
        for _ in 0..<100 where !(viewer.shown.view is WebPageView) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await answer("window.ready", from: try #require(viewer.shown.view as? WebPageView)) == "b")
        viewer.jump(to: 0)
        #expect(viewer.accessibilityLabel() == "Option A: Dense")
        viewer.onDismiss()
    }

    @Test func aPageCanTakeTheAppsColors() async throws {
        let before = WebPage.colors
        defer { WebPage.colors = before }
        WebPage.colors = ["text": "#123456", "background": "#abcdef"]
        let page = WebPageView(Data("""
            <html style="margin: 1px"><body style="color: var(--pcode-text, red); background: var(--pcode-none, #ff0000)"><script>
            const style = getComputedStyle(document.body);
            window.facts = [style.color, style.backgroundColor, document.documentElement.style.margin].join(' ')</script>
            """.utf8))
        #expect(try await answer("window.facts", from: page) == "rgb(18, 52, 86) rgb(255, 0, 0) 1px")
        // An open page follows a change of theme.
        WebPage.colors["text"] = "#0a141e"
        _ = try await page.callAsyncJavaScript("await new Promise(done => setTimeout(done, 100))", contentWorld: .page)
        #expect(try await answer("getComputedStyle(document.body).color", from: page) == "rgb(10, 20, 30)")
        page.close()
        // Another look is another picture.
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("a.html", "a"), store = WebPage.PictureStore(folder)
        #expect(store.name(of: file, look: "dark #123456") != store.name(of: file, look: "dark #654321"))
    }

    @Test func aPageBesideTheConversationFollowsItsFile() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quotes: [ComposerQuote] = []
        let file = try write("a.html", "")
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 420, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        let view = PagePreviewView(file: file) { quotes.append($0) }
        view.frame = CGRect(x: 0, y: 0, width: 420, height: 500)
        try #require(window.contentView).addSubview(view)
        func html(_ name: String) -> String {
            "<!doctype html><body style='height: 4000px'>\(name)<script>window.ready = '\(name)'; window.pcodeState = () => ({ size: 3 })</script>"
        }
        func wait(_ isDone: () -> Bool) async throws {
            for _ in 0..<300 where !isDone() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(isDone())
        }
        view.show(html("one"))
        try await wait { view.page != nil }
        let first = try #require(view.page)
        #expect(try await answer("window.ready", from: first) == "one")
        await first.scroll(to: CGPoint(x: 0, y: 700))
        #expect(await first.scrolled().y == 700)

        view.show(html("two"))
        // The old one shows until the new one is ready.
        #expect(view.page === first && view.coming != nil)
        try await wait { view.page !== first }
        let second = try #require(view.page)
        #expect(try await answer("window.ready", from: second) == "two")
        #expect(await second.scrolled().y == 700)
        #expect(first.superview == nil && view.coming == nil)

        try await wait { view.askButton.toolTip == MediaViewer.settingsLabel }
        view.askButton.performClick(nil)
        try await wait { quotes.count == 1 }
        #expect(quotes[0].text.contains("set to: `{\"size\":3}`"))

        // What is being marked stays as it is until the reader is done.
        view.toggleMarking()
        #expect(!InspectorEscapeMonitor.shouldHandleEscape(firstResponder: view, allowInTextView: false, allowInWebView: true))
        view.show(html("lost"))
        view.show(html("three"))
        #expect(view.coming == nil && view.page === second)
        view.layoutSubtreeIfNeeded()
        try #require(view.marker).pick(at: CGPoint(x: 100, y: 100))
        try await wait { view.marker?.selector.area != nil }
        view.cancelOperation(nil)
        #expect(view.marker != nil && view.marker?.selector.area == nil)
        view.cancelOperation(nil)
        #expect(view.marker == nil)
        try await wait { view.page !== second }
        let third = try #require(view.page)
        #expect(try await answer("window.ready", from: third) == "three")

        // Changed and changed back while marking: what shows is already right.
        view.toggleMarking()
        view.show(html("four"))
        view.show(html("three"))
        view.toggleMarking()
        #expect(view.coming == nil && view.page === third)
        // One that breaks leaves the one before it.
        view.show(html("broken"))
        try #require(view.coming).onStop()
        #expect(view.page === third && view.coming == nil)
        view.close()
    }

    @Test func theLargeViewRunsThePageAndLeadsToItsSource() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("a.html", "<input autofocus><script>window.ready = 'yes'</script>")
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        var source: URL?
        var beside: URL?
        #expect(WorkspacePreview.showMedia([file], at: 0, source: { source = $0 }, beside: { beside = $0 }, from: content))
        let viewer = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        for _ in 0..<100 where !(viewer.shown.view is WebPageView) { try await Task.sleep(for: .milliseconds(20)) }
        let page = try #require(viewer.shown.view as? WebPageView)
        #expect(try await answer("window.ready", from: page) == "yes")

        func press(_ keyCode: UInt16, _ characters: String = "") throws -> Bool {
            viewer.handles(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: keyCode)))
        }
        // What is typed goes to the page; Escape still closes it.
        #expect(page.isFocused)
        #expect(try !press(124))
        #expect(try !press(18, "1"))
        viewer.viewSource()
        #expect(source?.path == file.path)
        #expect(WorkspacePreview.active(in: window) == nil)

        #expect(WorkspacePreview.showMedia([file], at: 0, beside: { beside = $0 }, from: content))
        let kept = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        kept.besideButton.performClick(nil)
        #expect(beside?.path == file.path && WorkspacePreview.active(in: window) == nil)

        #expect(WorkspacePreview.showMedia([file], at: 0, from: content))
        let again = try #require(WorkspacePreview.active(in: window)?.subviews.first as? MediaViewer)
        #expect(again.handles(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))))
        #expect(WorkspacePreview.active(in: window) == nil)
    }
}
