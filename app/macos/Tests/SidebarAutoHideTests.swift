import AppKit
import Combine
import Foundation
import Testing
@testable import Pcode

@MainActor
final class SidebarAutoHideTests {
    nonisolated(unsafe) private var suites: [String] = []

    deinit {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    private final class Host: SidebarAutoHideHost {
        var window: NSWindow?
        var showingDirectoryPicker = false
        var sidebarHideBlocked = false
        var willTurnOn = 0
        var didHide = 0
        func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat { 240 }
        func sidebarAutoHideWillTurnOn() { willTurnOn += 1 }
        func sidebarDidHide() { didHide += 1 }
    }

    /// A window with its content under the title bar, like the app's, and a pointer to place.
    private final class PointerWindow: NSWindow {
        var pointer = NSPoint.zero
        override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    }

    private func make(autoHide: Bool = false) -> (SidebarAutoHide, Host, UserDefaults) {
        let suite = "pcode-sidebar-autohide-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(autoHide, forKey: SidebarAutoHide.defaultsKey)
        let sidebar = SidebarAutoHide(defaults: defaults)
        let host = Host()
        sidebar.host = host
        return (sidebar, host, defaults)
    }

    @Test func sidebarWidthPersistsWithoutChangingAutoHide() {
        let (sidebar, _, defaults) = make(autoHide: true)
        sidebar.width = 320
        let restored = SidebarAutoHide(defaults: defaults)
        #expect(restored.width == 320)
        #expect(restored.autoHide)
    }

    @Test func draggingOneFolderOnlyPublishesItsIntermediateSizesToThatSection() throws {
        let (_, _, defaults) = make()
        let heights = FolderHeights(defaults: defaults)
        let a = Paths.normalize("/tmp/sidebar-a")
        let b = Paths.normalize("/tmp/sidebar-b")
        heights.set(200, for: a)
        heights.set(200, for: b)
        let first = try #require(heights.custom[a])
        let second = try #require(heights.custom[b])
        var listChanges = 0
        var firstChanges = 0
        var secondChanges = 0
        let subscriptions = [
            heights.objectWillChange.sink { listChanges += 1 },
            first.objectWillChange.sink { firstChanges += 1 },
            second.objectWillChange.sink { secondChanges += 1 },
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        for height in 200...240 { heights.set(CGFloat(height), for: a) }
        #expect(listChanges == 0)
        #expect(firstChanges == 40)
        #expect(secondChanges == 0)
        #expect(FolderHeights(defaults: defaults).custom[a]?.value == 240)
        heights.set(nil, for: a)
        #expect(listChanges == 1)
        #expect(FolderHeights(defaults: defaults).custom[a] == nil)
    }

    @MainActor @Test func hidingReturnsTheKeyboardOnlyIfItWasTaken() async throws {
        let (sidebar, host, _) = make(autoHide: true)
        func hide() async throws {
            sidebar.scheduleHide()
            for _ in 0..<100 where sidebar.revealed { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!sidebar.revealed)
        }
        sidebar.reveal(keepingFocus: true)
        try await hide()
        #expect(host.didHide == 0)
        // Only that once: search takes the keyboard, so it goes back afterwards.
        sidebar.reveal()
        try await hide()
        #expect(host.didHide == 1)
    }

    @Test func pointerInTheTitleBarOverTheSidebarKeepsItOpen() async throws {
        let (sidebar, host, _) = make(autoHide: true)
        let window = PointerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        host.window = window
        let titleBarY = window.frame.height - 5
        try #require(titleBarY > window.contentLayoutRect.maxY)
        sidebar.reveal()

        window.pointer = NSPoint(x: 220, y: titleBarY)
        sidebar.scheduleHide()
        try await Task.sleep(for: .milliseconds(500))
        #expect(sidebar.revealed)

        // Past the sidebar's edge, the title bar belongs to the session.
        window.pointer = NSPoint(x: 600, y: titleBarY)
        sidebar.scheduleHide()
        for _ in 0..<100 where sidebar.revealed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!sidebar.revealed)
    }

    @Test func slidingEdgesStepOverWholePixels() {
        #expect(SlidingLeadingEdge.snapped(103.3, scale: 2) == 103.5)
        #expect(SlidingLeadingEdge.snapped(-103.3, scale: 2) == -103.5)
        #expect(SlidingLeadingEdge.snapped(103.3, scale: 1) == 103)
    }

    @Test func terminalKeepsItsWidthUntilTheSidebarStops() {
        #expect(TerminalWidthHold.width(available: 900, settled: 1100, sliding: true) == 1100)
        #expect(TerminalWidthHold.width(available: 900, settled: 1100, sliding: false) == 900)
        #expect(TerminalWidthHold.width(available: 900, settled: nil, sliding: true) == 900)
    }

    @Test func loadsAndPersistsTheAutoHideSetting() {
        let (sidebar, _, defaults) = make(autoHide: true)
        #expect(sidebar.autoHide)
        sidebar.toggleAutoHide()
        #expect(!sidebar.autoHide)
        #expect(defaults.bool(forKey: SidebarAutoHide.defaultsKey) == false)
    }

    @Test func turningAutoHideOnHidesTheSidebarAndTellsTheHost() {
        let (sidebar, host, _) = make()
        #expect(sidebar.visible)
        sidebar.toggleAutoHide()
        #expect(sidebar.autoHide)
        #expect(!sidebar.revealed)
        #expect(!sidebar.visible)
        #expect(host.willTurnOn == 1)
        #expect(host.didHide == 1)
    }

    @Test func turningAutoHideOffDropsTheRevealAndLeavesTheHostAlone() {
        let (sidebar, host, _) = make(autoHide: true)
        sidebar.reveal()
        sidebar.isResizing = true
        sidebar.toggleAutoHide()
        #expect(!sidebar.autoHide)
        #expect(!sidebar.revealed)
        #expect(!sidebar.isResizing)
        #expect(sidebar.visible)
        #expect(host.willTurnOn == 0)
        #expect(host.didHide == 0)
    }

    @Test func revealOnlyOpensAnAutoHiddenSidebar() {
        let (pinned, _, _) = make()
        pinned.reveal()
        #expect(!pinned.revealed)

        let (hidden, _, _) = make(autoHide: true)
        hidden.reveal()
        #expect(hidden.revealed)
        #expect(hidden.visible)
    }

    @Test func menuTrackingDepthNeverGoesNegative() {
        let (sidebar, _, _) = make(autoHide: true)
        sidebar.menuDidBeginTracking()
        sidebar.menuDidBeginTracking()
        #expect(sidebar.menuTrackingDepth == 2)
        sidebar.menuDidEndTracking()
        sidebar.menuDidEndTracking()
        sidebar.menuDidEndTracking()
        #expect(sidebar.menuTrackingDepth == 0)
    }

    @Test func losingKeyHidesARevealedSidebarUnlessTheHostBlocksIt() {
        let (sidebar, host, _) = make(autoHide: true)
        sidebar.reveal()
        host.sidebarHideBlocked = true
        sidebar.windowDidResignKey()
        #expect(sidebar.revealed)

        host.sidebarHideBlocked = false
        sidebar.windowDidResignKey()
        #expect(!sidebar.revealed)
    }

    @Test func keyboardResizingKeepsTheRevealedSidebarMounted() {
        let (sidebar, _, _) = make(autoHide: true)
        sidebar.reveal()
        sidebar.dividerFocused = true
        sidebar.windowDidResignKey()
        #expect(sidebar.revealed)
        sidebar.dividerFocused = false
        sidebar.windowDidResignKey()
        #expect(!sidebar.revealed)
    }

    @Test func openPopoverKeepsTheSidebarRevealed() {
        let (sidebar, _, _) = make(autoHide: true)
        sidebar.reveal()
        sidebar.isShowingPopover = true
        sidebar.windowDidResignKey()
        #expect(sidebar.revealed)
        sidebar.isShowingPopover = false
        sidebar.windowDidResignKey()
        #expect(!sidebar.revealed)
    }

    @Test func windowCloseResetsDragAndRevealState() {
        let (sidebar, _, _) = make(autoHide: true)
        sidebar.reveal()
        sidebar.isResizing = true
        sidebar.isDropTargeted = true
        sidebar.isDraggingFolder = true
        sidebar.windowWillClose()
        #expect(!sidebar.revealed)
        #expect(!sidebar.isResizing)
        #expect(!sidebar.isDropTargeted)
        #expect(!sidebar.isDraggingFolder)
    }
}
