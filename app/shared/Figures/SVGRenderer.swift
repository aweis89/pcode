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

    private struct Job {
        let svg: Data
        let pixels: CGSize
        let done: (CGImage?) -> Void
    }

    private var waiting: [Job] = []
    private var current: Job?
    /// Counts jobs, so an answer that comes after its job was given up on is dropped.
    private var ticket = 0
    private(set) var view: WKWebView?

    /// `pixels` is the picture's size in pixels, in the SVG's own proportions. Nil if WebKit
    /// can't draw it in time.
    func draw(_ svg: Data, pixels: CGSize, done: @escaping (CGImage?) -> Void) {
        guard pixels.width >= 1, pixels.height >= 1 else { return done(nil) }
        waiting.append(Job(svg: svg, pixels: pixels, done: done))
        startNext()
    }

    func draw(_ svg: Data, pixels: CGSize) async -> CGImage? {
        await withCheckedContinuation { answer in draw(svg, pixels: pixels) { answer.resume(returning: $0) } }
    }

    private final class Answer: @unchecked Sendable { var image: CGImage? }

    /// `draw` for a background thread, which it holds until the picture is there. Nil on the
    /// main thread, where waiting for WebKit would never end.
    nonisolated static func drawAndWait(_ svg: Data, pixels: CGSize) -> CGImage? {
        guard !Thread.isMainThread else { return nil }
        let answer = Answer(), isDone = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            shared.draw(svg, pixels: pixels) {
                answer.image = $0
                isDone.signal()
            }
        }
        isDone.wait()
        return answer.image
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
        let allowed = secondsAllowed + (view == nil ? Self.secondsToStart : 0)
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
            finish(nil)
        }
    }

    private func finish(_ image: CGImage?) {
        let job = current
        current = nil
        startNext()
        job?.done(image)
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
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let self, self.ticket == ticket, current != nil else { return }
            #if canImport(AppKit)
            finish(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #else
            finish(image?.cgImage)
            #endif
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(webView)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(webView) }

    private func fail(_ webView: WKWebView) {
        guard webView === view else { return }
        view = nil
        if current != nil { finish(nil) }
    }
}
