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
        let target = CGSize(width: next.width, height: next.height)
        // A view in no window has no SwiftUI layout to follow: size it directly, as the
        // offscreen stage that captures it keeps the view's own size.
        if view.window == nil { view.setFrameSize(target) }
        let applied = await settleLayout(of: view, to: target)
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

    /// Waits up to ~1 s for `view` to reach `target` (or just for a layout pass when nil),
    /// then for the page to report it. True when the page's CSS viewport matches.
    @discardableResult
    private func settleLayout(of view: WKWebView, to target: CGSize?) async -> Bool {
        if let target {
            for _ in 0..<20 where view.bounds.size != target {
                guard canKeepSettling else { return false }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        // One more beat for SwiftUI and WebKit to finish the pass.
        try? await Task.sleep(nanoseconds: 50_000_000)
        guard let target else { return true }
        guard view.bounds.size == target, canKeepSettling else { return false }
        // Wait (briefly) until the page itself reports the new width. Page zoom scales CSS
        // pixels, so compare only at 100%.
        guard view.pageZoom == 1 else { return true }
        for _ in 0..<5 {
            guard canKeepSettling else { return false }
            let page = await evalBridge(
                "({ok: true, width: innerWidth, height: innerHeight})",
                arguments: [:], in: nil, timeoutSeconds: 1
            )
            guard let width = (page["width"] as? NSNumber)?.doubleValue else { return false }
            if Int(width.rounded()) == Int(target.width) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    /// Settling runs page script, so it stops as soon as the agent loses the tab.
    private var canKeepSettling: Bool {
        !isClosed && !agentActionRevoked && !isAgentBlocked
    }
}
