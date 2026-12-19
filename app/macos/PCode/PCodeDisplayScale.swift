import AppKit

/// The backing scale to draw at when a view has no window yet (or is leaving one).
///
/// `NSScreen.main` is not a cheap property: it asks WindowServer which Space and screen
/// hold the key window. Views called it from `viewDidMoveToWindow`, `layout` and
/// offscreen measuring, so a transcript unmounting a stack of rows made one synchronous
/// WindowServer round trip per row; with WindowServer busy (a display reconfigure) one
/// such pass held the main thread for seconds. Read `window?.backingScaleFactor` first
/// and fall back to this, which is refreshed only when the screens actually change.
@MainActor
enum PCodeDisplayScale {
    private static var cached: CGFloat?
    private static var observer: NSObjectProtocol?

    static var fallback: CGFloat {
        if let cached { return cached }
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        cached = scale
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { cached = nil }
            }
        }
        return scale
    }

    /// `view`'s window scale, else the cached main-screen scale.
    static func of(_ view: NSView) -> CGFloat {
        view.window?.backingScaleFactor ?? fallback
    }
}
