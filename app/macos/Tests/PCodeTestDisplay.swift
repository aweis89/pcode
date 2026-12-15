import AppKit
import XCTest
@testable import Ghostty

/// Where UI tests put their windows: Pcode's virtual display (`PCodeVirtualDisplay`), so
/// a test run never pops windows up over the user's work.
///
/// **Every test that puts a window on screen goes through here.** Instead of
/// `window.orderFrontRegardless()` / `orderFront(nil)`, call
/// `PCodeTestDisplay.show(window)`; it places the window on the virtual display and
/// orders it in without activating the test host. The test still gets a real,
/// unoccluded on-screen window (WebKit renders, occlusion reads visible, screenshots
/// work).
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

    /// Put `window` on the test display (no-op when there is none).
    static func place(_ window: NSWindow) {
        guard let screen else { return }
        let target = placement(for: window.frame, on: screen.visibleFrame, index: shown)
        shown += 1
        window.setFrame(target, display: false)
    }

    /// Place `window` and order it in front, without activating the test host.
    static func show(_ window: NSWindow) {
        place(window)
        window.orderFrontRegardless()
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
