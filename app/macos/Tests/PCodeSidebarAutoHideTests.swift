import AppKit
import Foundation
import Testing
@testable import Ghostty

@MainActor
final class PCodeSidebarAutoHideTests {
    nonisolated(unsafe) private var suites: [String] = []

    deinit {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    private final class Host: PCodeSidebarAutoHideHost {
        var window: NSWindow?
        var showingDirectoryPicker = false
        var sidebarHideBlocked = false
        var willTurnOn = 0
        var didHide = 0
        func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat { 240 }
        func sidebarAutoHideWillTurnOn() { willTurnOn += 1 }
        func sidebarDidHide() { didHide += 1 }
    }

    private func make(autoHide: Bool = false) -> (PCodeSidebarAutoHide, Host, UserDefaults) {
        let suite = "pcode-sidebar-autohide-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(autoHide, forKey: PCodeSidebarAutoHide.defaultsKey)
        let sidebar = PCodeSidebarAutoHide(defaults: defaults)
        let host = Host()
        sidebar.host = host
        return (sidebar, host, defaults)
    }

    @Test func loadsAndPersistsTheAutoHideSetting() {
        let (sidebar, _, defaults) = make(autoHide: true)
        #expect(sidebar.autoHide)
        sidebar.toggleAutoHide()
        #expect(!sidebar.autoHide)
        #expect(defaults.bool(forKey: PCodeSidebarAutoHide.defaultsKey) == false)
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
