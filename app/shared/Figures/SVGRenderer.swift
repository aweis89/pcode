import CoreGraphics
import WebKit

/// Draws SVG with WebKit. AppKit leaves out arrowheads (`<marker>`) and some type, and UIKit
/// has no SVG at all.
///
/// One hidden web view draws every SVG, one at a time. Each is shown as an image in a page of
/// its own, where WebKit runs no scripts and loads nothing the SVG names; the page's own rules
/// say the same again.
@MainActor final class SVGRenderer: NSObject, WKNavigationDelegate {
    static let shared = SVGRenderer()

    /// An SVG this slow would hold up every one after it.
    var secondsAllowed: TimeInterval = 5
    /// The web view is its own process: let it go once nothing has needed it for a while.
    private static let secondsKept: TimeInterval = 120

    /// More for the first one, which waits for WebKit's processes to start.
    private static let secondsToStart: TimeInterval = 15
    private var hasStarted = false

    enum Failure: Error {
        /// WebKit makes nothing of it. Something less strict might.
        case unreadable
        /// It takes too long or too much memory: don't try it anywhere else.
        case tooMuch
    }
    typealias Answer = Result<CGImage, Failure>

    private struct Job {
        let svg: Data
        let pixels: CGSize
        let done: (Answer) -> Void
    }

    private var waiting: [Job] = []
    private var current: Job?
    /// Counts jobs, so an answer that comes after its job was given up on is dropped.
    private var ticket = 0
    private(set) var view: WKWebView?

    /// `pixels` is the picture's size in pixels, in the SVG's own proportions.
    /// The caller has asked `SVGWeight` about it.
    func draw(_ svg: Data, pixels: CGSize, done: @escaping (Answer) -> Void) {
        guard pixels.width >= 1, pixels.height >= 1 else { return done(.failure(.unreadable)) }
        waiting.append(Job(svg: svg, pixels: pixels, done: done))
        startNext()
    }

    func draw(_ svg: Data, pixels: CGSize) async -> CGImage? {
        await withCheckedContinuation { answer in draw(svg, pixels: pixels) { answer.resume(returning: try? $0.get()) } }
    }

    private final class Box: @unchecked Sendable { var answer: Answer = .failure(.unreadable) }

    /// `draw` for a background thread, which it holds until the picture is there. Never
    /// draws on the main thread, where waiting for WebKit would never end.
    nonisolated static func drawAndWait(_ svg: Data, pixels: CGSize) -> Answer {
        guard SVGWeight.isBearable(svg) else { return .failure(.tooMuch) }
        guard !Thread.isMainThread else { return .failure(.unreadable) }
        let box = Box(), isDone = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            shared.draw(svg, pixels: pixels) {
                box.answer = $0
                isDone.signal()
            }
        }
        isDone.wait()
        return box.answer
    }

    private func startNext() {
        guard current == nil else { return }
        ticket += 1
        let ticket = ticket
        guard !waiting.isEmpty else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.secondsKept) { [weak self] in
                guard let self, self.ticket == ticket else { return }
                view = nil
            }
            return
        }
        let job = waiting.removeFirst()
        current = job
        let allowed = secondsAllowed + (hasStarted ? 0 : Self.secondsToStart)
        hasStarted = true
        let view = view ?? makeView()
        self.view = view
        let scale = Self.scale
        view.frame = CGRect(x: 0, y: 0, width: job.pixels.width / scale, height: job.pixels.height / scale)
        view.loadHTMLString(
            """
            <!DOCTYPE html><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
            <style>html,body{margin:0;overflow:hidden}img{display:block;width:100vw;height:100vh}</style>
            <img src="data:image/svg+xml;base64,\(job.svg.base64EncodedString())">
            """, baseURL: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + allowed) { [weak self] in
            guard let self, self.ticket == ticket, current != nil else { return }
            self.view = nil
            finish(.failure(.tooMuch))
        }
    }

    private func finish(_ answer: Answer) {
        let job = current
        current = nil
        startNext()
        job?.done(answer)
    }

    /// What a web view outside any window draws at.
    private static var scale: CGFloat {
        #if canImport(AppKit)
        NSScreen.main?.backingScaleFactor ?? 1
        #else
        UITraitCollection.current.displayScale
        #endif
    }

    private func makeView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        #if canImport(AppKit)
        // The only way to a see-through page on the Mac.
        view.setValue(false, forKey: "drawsBackground")
        #else
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        #endif
        view.navigationDelegate = self
        return view
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === view, current != nil else { return }
        let ticket = ticket
        // The page loads all the same around an SVG WebKit couldn't read. Our own question
        // is answered though the page's scripts are off.
        webView.evaluateJavaScript("document.images[0].naturalWidth") { [weak self] width, _ in
            guard let self, self.ticket == ticket, current != nil else { return }
            guard let width = width as? Double, width > 0 else { return finish(.failure(.unreadable)) }
            webView.takeSnapshot(with: nil) { [weak self] image, _ in
                guard let self, self.ticket == ticket, current != nil else { return }
                #if canImport(AppKit)
                let drawn = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                #else
                let drawn = image?.cgImage
                #endif
                finish(drawn.map(Answer.success) ?? .failure(.unreadable))
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(webView, .unreadable) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(webView, .unreadable)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(webView, .tooMuch) }

    private func fail(_ webView: WKWebView, _ failure: Failure) {
        guard webView === view else { return }
        view = nil
        if current != nil { finish(.failure(failure)) }
    }
}
