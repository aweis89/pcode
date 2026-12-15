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
/// One display serves the whole test process; it goes away when the run finishes.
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

    private static var cachedScreen: NSScreen??
    private static var observer: Observer?

    /// The virtual display's screen, created on first use; nil when visible tests were
    /// asked for or the display can't be made.
    static var screen: NSScreen? {
        if let cached = cachedScreen { return cached }
        var made: NSScreen?
        if !isVisibleRequested, case .success = PCodeVirtualDisplay.shared.acquire(holder) {
            made = PCodeVirtualDisplay.shared.waitForScreen()
            if made == nil { PCodeVirtualDisplay.shared.release(holder) }
            registerTeardown()
        }
        cachedScreen = .some(made)
        return made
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
    static func place(_ window: NSWindow) {
        guard let screen, !window.frame.intersects(screen.frame) else { return }
        var root = window
        while let parent = root.parent { root = parent }
        if root !== window, root.frame.intersects(screen.frame) {
            // The parent already lives on the test display: only this child is astray.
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
        place(window)
        window.orderFrontRegardless()
    }

    // MARK: - Automatic placement

    private static var installed = false

    /// Hook `NSWindow`'s ordering so every window ordered in lands on the test display,
    /// and make the display now, so the hook never has to spin the run loop mid-order.
    /// Called once when the test bundle loads (`PCodeTestBundle`).
    static func install() {
        guard !installed, !isVisibleRequested else { return }
        installed = true
        guard screen != nil else { return }
        swap(#selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.pcodeTest_order(_:relativeTo:)))
        swap(#selector(NSWindow.orderFrontRegardless), #selector(NSWindow.pcodeTest_orderFrontRegardless))
        swap(#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.pcodeTest_makeKeyAndOrderFront(_:)))
    }

    private static func swap(_ original: Selector, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(NSWindow.self, original),
              let b = class_getInstanceMethod(NSWindow.self, replacement) else { return }
        method_exchangeImplementations(a, b)
    }

    /// Called from the hooks, which AppKit only invokes on the main thread.
    nonisolated static func adopt(_ window: NSWindow) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { place(window) }
    }

    private static func registerTeardown() {
        guard observer == nil else { return }
        let made = Observer()
        observer = made
        XCTestObservationCenter.shared.addTestObserver(made)
    }

    /// Ends the display when the test bundle finishes. Process exit removes it too, so
    /// this only keeps the arrangement tidy for the rest of the run's lifetime.
    private final class Observer: NSObject, XCTestObservation {
        func testBundleDidFinish(_ testBundle: Bundle) {
            MainActor.assumeIsolated {
                PCodeVirtualDisplay.shared.release(PCodeTestDisplay.holder)
                PCodeTestDisplay.cachedScreen = nil
            }
        }
    }
}

/// After `install()` swaps implementations, each `pcodeTest_` call below runs AppKit's
/// original method.
extension NSWindow {
    @objc fileprivate func pcodeTest_order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place != .out { PCodeTestDisplay.adopt(self) }
        pcodeTest_order(place, relativeTo: otherWin)
    }

    @objc fileprivate func pcodeTest_orderFrontRegardless() {
        PCodeTestDisplay.adopt(self)
        pcodeTest_orderFrontRegardless()
    }

    @objc fileprivate func pcodeTest_makeKeyAndOrderFront(_ sender: Any?) {
        PCodeTestDisplay.adopt(self)
        pcodeTest_makeKeyAndOrderFront(sender)
    }
}

/// The test bundle's `NSPrincipalClass`: XCTest instantiates it when it loads the bundle,
/// before any XCTest or Swift Testing test runs. Set by the GhosttyTests target's
/// `INFOPLIST_KEY_NSPrincipalClass` (app/ghostty/patches).
@objc(PCodeTestBundle)
final class PCodeTestBundle: NSObject {
    override init() {
        super.init()
        if Thread.isMainThread {
            MainActor.assumeIsolated { PCodeTestDisplay.install() }
        } else {
            DispatchQueue.main.sync { PCodeTestDisplay.install() }
        }
    }
}
