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
enum DisplayScale {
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

extension NSScreen {
    /// Vendor and product IDs of Pcode's off-screen GUI Sandbox virtual display (`VirtualDisplay`).
    nonisolated static let pcodeVirtualVendorID: UInt32 = 0x5043  // "PC"
    nonisolated static let pcodeVirtualProductID: UInt32 = 0x4755  // "GU"

    @MainActor
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    nonisolated static func isPcodeVirtualDisplay(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == pcodeVirtualVendorID
            && CGDisplayModelNumber(id) == pcodeVirtualProductID
    }

    @MainActor
    var isPcodeVirtualDisplay: Bool {
        Self.displayID(of: self).map(Self.isPcodeVirtualDisplay) ?? false
    }

    /// Real displays only, excluding Pcode's off-screen GUI Sandbox virtual display.
    /// Falls back to `NSScreen.screens` on a headless Mac where no physical display exists.
    @MainActor
    static var physicalScreens: [NSScreen] {
        let real = screens.filter { !$0.isPcodeVirtualDisplay }
        return real.isEmpty ? screens : real
    }

    /// Index of the screen to place user-facing UI on: the physical screen holding `mouse`,
    /// else `preferred` (if physical), else `main` (if physical), else the first physical screen,
    /// falling back to index 0 when only virtual displays exist. `main` is evaluated lazily to
    /// avoid a WindowServer round-trip when `mouse` or `preferred` already resolves.
    nonisolated static func preferredPhysicalIndex(
        screens: [(frame: CGRect, isVirtual: Bool)],
        mouse: CGPoint,
        preferred: Int? = nil,
        main: () -> Int? = { nil }
    ) -> Int? {
        if let underMouse = screens.firstIndex(where: { !$0.isVirtual && $0.frame.contains(mouse) }) {
            return underMouse
        }
        if let preferred, screens.indices.contains(preferred), !screens[preferred].isVirtual {
            return preferred
        }
        if let mainIndex = main(), screens.indices.contains(mainIndex), !screens[mainIndex].isVirtual {
            return mainIndex
        }
        return screens.firstIndex(where: { !$0.isVirtual }) ?? (screens.isEmpty ? nil : 0)
    }

    /// The physical screen to show user-facing UI (alerts, floating panels) on, never picking
    /// Pcode's off-screen GUI Sandbox virtual display while a real display exists.
    @MainActor
    static func userScreen(preferred: NSScreen? = nil, mouse: NSPoint = NSEvent.mouseLocation) -> NSScreen? {
        let all = screens
        let index = preferredPhysicalIndex(
            screens: all.map { ($0.frame, $0.isPcodeVirtualDisplay) },
            mouse: mouse,
            preferred: preferred.flatMap { all.firstIndex(of: $0) },
            main: { main.flatMap { all.firstIndex(of: $0) } }
        )
        return index.map { all[$0] }
    }
}
