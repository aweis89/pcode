import AppKit
import ObjectiveC
import XCTest
@testable import Ghostty

/// Where UI tests put their windows: Pcode's virtual display (`PCodeVirtualDisplay`), so
/// a test run never pops windows up over the user's work.
///
/// **This is automatic.** The test bundle's principal class (`PCodeTestBundle`, set as
/// `NSPrincipalClass` by the GhosttyTests target) hooks `NSWindow`'s ordering methods
/// before any test runs, so every window a test or the app code under test orders in
/// (`orderFront`, `makeKeyAndOrderFront`, `orderFrontRegardless`, `showWindow`, panels,
/// child windows) is first moved onto the virtual display. The test still gets a real,
/// unoccluded on-screen window (WebKit renders, occlusion reads visible, screenshots
/// work). `PCodeTestDisplay.show(window)` remains as the explicit spelling.
///
/// Only ordering is hooked: code that repositions an already-visible window against
/// `NSScreen.main` moves it back to the real screen. Placement also shrinks windows to
/// fit the display and cascades them in test order, so assert relative geometry, not
/// absolute frames.
///
/// Only a test that orders a window or explicitly requests a screen needs a display.
/// Avoid creating and destroying the display per run: every create or destroy is a
/// monitor hot-plug for the whole machine (see `PCodeVirtualDisplay`). The test process
/// adopts the Pcode display already online, else asks the running Pcode.app to make it
/// (it then lingers for the next run), and only makes its own when no Pcode.app answers.
/// `PCODE_TESTS_VISIBLE=1` puts windows on the main screen instead, to watch a test. When
/// macOS can't make the display (CI, an old system) windows stay where they were
/// created, as before.
@MainActor
enum PCodeTestDisplay {
    static let holder = "tests"

    /// `PCODE_TESTS_VISIBLE=1`: show test windows on the main screen, for debugging.
    static var isVisibleRequested: Bool {
        ProcessInfo.processInfo.environment["PCODE_TESTS_VISIBLE"] == "1"
    }

    /// The display could not be had at all (CI, an old system): stop asking.
    private static var unavailable = false

    // Acquiring a display can pump the run loop waiting for the provider or AppKit.
    // Finish placing any windows ordered during that wait before showing them, rather
    // than recursively requesting displays or letting a window flash on a real screen.
    private static var acquiring = false
    private static var pendingOrders: [(window: NSWindow, perform: () -> Void)] = []

    /// The virtual display's screen, got on first use and held for the whole process;
    /// nil when visible tests were asked for or the display can't be had.
    ///
    /// Looked up by display ID each time rather than cached, so it reflects the frame
    /// after the owner moves it. If the display goes away mid-run (its owner quit), the
    /// next call gets one again rather than letting windows fall onto real screens.
    ///
    /// Never released early: on release macOS moves any window a test leaked onto a real
    /// screen, which is exactly the pop-up this avoids.
    static var screen: NSScreen? {
        withPendingOrders(resolveScreen)
    }

    @discardableResult
    static func withPendingOrders(_ lookup: () -> NSScreen?) -> NSScreen? {
        guard !acquiring else { return nil }
        acquiring = true
        let target = lookup()
        acquiring = false
        while !pendingOrders.isEmpty {
            let order = pendingOrders.removeFirst()
            if let target { place(order.window, on: target) }
            order.perform()
        }
        return target
    }

    private static func resolveScreen() -> NSScreen? {
        guard !isVisibleRequested, !unavailable else { return nil }
        let display = PCodeVirtualDisplay.shared
        if display.isActive, let screen = display.screen { return screen }
        if case .success = display.acquire(holder, providerWait: 5), let screen = display.waitForScreen() {
            return screen
        }
        display.release(holder)
        unavailable = true
        return nil
    }

    /// Whether `frame` already sits on `screen` (its centre does; a sliver of overlap
    /// at the corner the display shares with a real screen doesn't count).
    private static func isOn(_ screen: NSScreen, _ frame: NSRect) -> Bool {
        screen.frame.contains(NSPoint(x: frame.midX, y: frame.midY))
    }

    /// `frame` moved onto `screen`'s visible area (Cocoa coordinates), keeping its size
    /// where it fits; cascaded a little per `index` so windows don't stack exactly.
    nonisolated static func placement(for frame: NSRect, on screen: NSRect, index: Int = 0) -> NSRect {
        let inset: CGFloat = 20
        let step = CGFloat(index % 8) * 24
        let width = min(frame.width, max(1, screen.width - inset * 2))
        let height = min(frame.height, max(1, screen.height - inset * 2))
        let x = screen.minX + inset + step
        let y = max(screen.minY, screen.maxY - inset - step - height)
        return NSRect(x: min(x, screen.maxX - width), y: y, width: width, height: height)
    }

    private static var shown = 0

    /// Put `window` on the test display (no-op when there is none, or when it is already
    /// there). A child window moves with its whole parent chain, so anchored panels and
    /// popups keep their position relative to their parent.
    private static func place(_ window: NSWindow, on screen: NSScreen) {
        guard !isOn(screen, window.frame) else { return }
        var root = window
        while let parent = root.parent { root = parent }
        if root !== window, isOn(screen, root.frame) {
            // The parent already lives on the test display, and this child was positioned
            // from something else (a real screen), so there's no offset worth keeping.
            window.setFrame(placement(for: window.frame, on: screen.visibleFrame, index: shown), display: false)
        } else {
            let before = root.frame
            let tree = descendants(of: root).map { ($0, $0.frame.origin) }
            root.setFrame(placement(for: before, on: screen.visibleFrame, index: shown), display: false)
            // AppKit carries child windows along with their parent only sometimes (not
            // ones it hasn't ordered in yet), so put each one at its old offset itself.
            let dx = root.frame.minX - before.minX, dy = root.frame.minY - before.minY
            for (child, origin) in tree {
                child.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
            }
        }
        shown += 1
    }

    private static func descendants(of window: NSWindow) -> [NSWindow] {
        (window.childWindows ?? []).flatMap { [$0] + descendants(of: $0) }
    }

    /// Place `window` and order it in front, without activating the test host.
    static func show(_ window: NSWindow) {
        order(window) { window.orderFrontRegardless() }
    }

    // MARK: - Automatic placement

    private static var installed = false

    /// Install only the hooks. Creating a monitor here would hot-plug a display for
    /// every test bundle load, even test discovery and suites that never show a window.
    /// Called once when the test bundle loads (`PCodeTestBundle`).
    static func install() {
        guard !installed, !isVisibleRequested else { return }
        installed = true
        swap(#selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.pcodeTest_order(_:relativeTo:)))
        swap(#selector(NSWindow.orderFrontRegardless), #selector(NSWindow.pcodeTest_orderFrontRegardless))
        swap(#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.pcodeTest_makeKeyAndOrderFront(_:)))
    }

    private static func swap(_ original: Selector, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(NSWindow.self, original),
              let b = class_getInstanceMethod(NSWindow.self, replacement) else { return }
        method_exchangeImplementations(a, b)
    }

    static func order(_ window: NSWindow, out: Bool = false, perform: @escaping () -> Void) {
        if out {
            pendingOrders.removeAll { $0.window === window }
            perform()
            return
        }
        // Include the initiating order: the window could close while we wait.
        pendingOrders.append((window, perform))
        if !acquiring { _ = screen }
    }
}

/// After `install()` swaps implementations, each `pcodeTest_` call below runs AppKit's
/// original method.
extension NSWindow {
    @objc fileprivate func pcodeTest_order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        PCodeTestDisplay.order(self, out: place == .out) { self.pcodeTest_order(place, relativeTo: otherWin) }
    }

    @objc fileprivate func pcodeTest_orderFrontRegardless() {
        PCodeTestDisplay.order(self) { self.pcodeTest_orderFrontRegardless() }
    }

    @objc fileprivate func pcodeTest_makeKeyAndOrderFront(_ sender: Any?) {
        PCodeTestDisplay.order(self) { self.pcodeTest_makeKeyAndOrderFront(sender) }
    }
}

/// The test bundle's `NSPrincipalClass`: XCTest instantiates it when it loads the bundle,
/// before any XCTest or Swift Testing test runs. Set by the GhosttyTests target's
/// `INFOPLIST_KEY_NSPrincipalClass` (app/ghostty/patches). XCTest loads bundles on the
/// main thread.
@objc(PCodeTestBundle)
final class PCodeTestBundle: NSObject {
    override init() {
        super.init()
        MainActor.assumeIsolated { PCodeTestDisplay.install() }
    }
}
