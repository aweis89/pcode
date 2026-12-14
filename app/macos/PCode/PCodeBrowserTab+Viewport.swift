import AppKit
import Foundation
import WebKit

extension PCodeBrowserTab {
    // MARK: - Device viewport emulation

    /// Sends a mobile Safari user agent while the override asks for one, else WebKit's own.
    /// Only later requests carry it; media queries react to the new size at once.
    func applyViewportUserAgent(to view: WKWebView) {
        let wanted = viewport?.mobileUserAgent == true ? PCodeBrowserViewport.mobileUserAgentString : nil
        if view.customUserAgent != wanted { view.customUserAgent = wanted }
    }

    /// The web view's frame, in points, that lays a page out at `viewport`'s CSS size:
    /// page zoom makes one CSS px `pageZoom` points wide. Rounded up to whole points so
    /// pixel snapping never leaves the page a CSS px short of a breakpoint.
    nonisolated static func viewportFrameSize(_ viewport: PCodeBrowserViewport, pageZoom: CGFloat) -> CGSize {
        let zoom = pageZoom.isFinite && pageZoom > 0 ? pageZoom : 1
        // The epsilon keeps float noise (1000 × 1.1 = 1100.0000000000002) from adding a point.
        func points(_ css: Int) -> CGFloat { (CGFloat(css) * zoom - 0.001).rounded(.up) }
        return CGSize(width: points(viewport.width), height: points(viewport.height))
    }

    /// The agent's `resize_viewport`: applies `params` (a `preset`, or `width` and `height`)
    /// and reports the size the page now lays out at.
    func agentResizeViewport(_ params: [String: Any]) async -> [String: Any] {
        switch PCodeBrowserViewport.parse(params) {
        case .unchanged:
            return ["ok": false, "error": "Give a `preset` (mobile, tablet, desktop, reset) or `width` and `height`."]
        case .invalid(let message):
            return ["ok": false, "error": message]
        case .set(let next):
            return await setViewportAndSettle(next)
        }
    }

    /// Sets the override and waits briefly for the web view to take the new size, so a
    /// following snapshot or screenshot sees the new layout. Returns the result fields.
    func setViewportAndSettle(_ next: PCodeBrowserViewport?) async -> [String: Any] {
        let view = webView
        let previous = viewport
        let userAgentChanged = (previous?.mobileUserAgent == true) != (next?.mobileUserAgent == true)
        viewport = next
        var result = PCodeBrowserViewport.resultFields(next)
        result["ok"] = true

        guard let next else {
            if view.window == nil, previous != nil {
                // A windowless view keeps the override's size we gave it below; give it back
                // the size an offscreen stage uses for a view with none of its own.
                view.setFrameSize(PCodeBrowserNativeInput.Stage.defaultSize)
            }
            result["message"] = view.window == nil
                ? "Viewport reset to responsive: the page fills the browser pane when the tab is shown."
                : "Viewport reset to responsive: the page fills the browser pane."
            await settleLayout(of: view, to: nil)
            return result
        }
        setPageZoom(view.pageZoom, on: view) // the frame below must follow the same zoom
        let target = Self.viewportFrameSize(next, pageZoom: view.pageZoom)
        // A view in no window has no SwiftUI layout to follow: size it directly, as the
        // offscreen stage that captures it keeps the view's own size.
        if view.window == nil { view.setFrameSize(target) }
        let applied = await settleLayout(of: view, to: target, cssWidth: next.width)
        var message = "Viewport set to \(next.label) CSS px."
        if !applied {
            message += " It hasn't applied yet (the browser pane may be hidden); it applies when the tab is next shown."
        } else if userAgentChanged {
            message += " The user agent changed too: reload for sites that pick a layout by user agent."
        }
        result["applied"] = applied
        result["message"] = message
        return result
    }

    /// Waits up to ~1 s for `view` to reach `target` points (or just for a layout pass when
    /// nil), then for the page to report `cssWidth`. True when the page's CSS viewport matches.
    @discardableResult
    private func settleLayout(of view: WKWebView, to target: CGSize?, cssWidth: Int = 0) async -> Bool {
        // Zoomed frames are fractional and layout may snap them to the pixel grid.
        func reached(_ target: CGSize) -> Bool {
            abs(view.bounds.width - target.width) < 1 && abs(view.bounds.height - target.height) < 1
        }
        if let target {
            for _ in 0..<20 where !reached(target) {
                guard canKeepSettling else { return false }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        // One more beat for SwiftUI and WebKit to finish the pass.
        try? await Task.sleep(nanoseconds: 50_000_000)
        guard let target else { return true }
        guard reached(target), canKeepSettling else { return false }
        // Wait (briefly) until the page itself reports the new CSS width.
        for _ in 0..<5 {
            guard canKeepSettling else { return false }
            let page = await evalBridge(
                "({ok: true, width: innerWidth, height: innerHeight})",
                arguments: [:], in: nil, timeoutSeconds: 1
            )
            guard let width = (page["width"] as? NSNumber)?.doubleValue else { return false }
            if abs(width - Double(cssWidth)) <= 1 { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    /// Settling runs page script, so it stops as soon as the agent loses the tab.
    private var canKeepSettling: Bool {
        !isClosed && !agentActionRevoked && !isAgentBlocked
    }
}
