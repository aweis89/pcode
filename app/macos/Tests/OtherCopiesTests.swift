import AppKit
import Foundation
import Testing
@testable import Pcode

@MainActor struct OtherCopiesTests {
    @Test func theQuestionCountsTheCopies() {
        #expect(OtherCopies.question(count: 1).title == "Replace the Pcode that's already open?")
        #expect(OtherCopies.question(count: 3).title == "Replace the 3 copies of Pcode already open?")
        #expect(OtherCopies.question(count: 1).keep == "Keep Both")
        #expect(OtherCopies.question(count: 3).keep == "Keep All")
        #expect(OtherCopies.question(count: 3).details.contains("the other copies close"))
        #expect(OtherCopies.question(count: 1).details.contains("unsaved file edits there are lost"))
    }

    @Test func waitsForAProcessToExit() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let pid = process.processIdentifier
        #expect(!OtherCopies.waitUntil(0.1) { OtherCopies.hasExited(pid) })
        process.terminate()
        #expect(OtherCopies.waitUntil(10) { OtherCopies.hasExited(pid) })
    }

    @Test func preferredPhysicalScreenSkipsVirtualDisplay() {
        let builtin = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let external = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        let sandbox = CGRect(x: 4072, y: -1080, width: 1920, height: 1080)
        let screens: [(frame: CGRect, isVirtual: Bool)] = [
            (builtin, false),
            (external, false),
            (sandbox, true),
        ]

        // Mouse and main both on the virtual display: never pick the virtual display.
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 4500, y: -500), preferred: 2, main: { 2 }) == 0)

        // Mouse on a physical display wins without querying `main`.
        var queriedMain = false
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 2000, y: 500), preferred: 0, main: {
                queriedMain = true
                return 0
            }) == 1)
        #expect(!queriedMain)

        // Mouse on virtual display falls back to physical preferred (still lazy), then physical main.
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 4500, y: -500), preferred: 1, main: {
                queriedMain = true
                return 0
            }) == 1)
        #expect(!queriedMain)
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 4500, y: -500), preferred: 2, main: { 1 }) == 1)

        // Headless fallback: only virtual display connected.
        #expect(NSScreen.preferredPhysicalIndex(
            screens: [(sandbox, true)], mouse: .zero, preferred: 0, main: { 0 }) == 0)
        #expect(NSScreen.preferredPhysicalIndex(screens: [], mouse: .zero) == nil)
    }

    @Test func alertCenteredOriginClampsInsideVisibleFrame() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 948)
        let origin = NSAlert.centeredOrigin(for: CGSize(width: 410, height: 220), in: screen)
        #expect(origin.x == 551)
        #expect(origin.y == 485)

        let negativeScreen = CGRect(x: -1440, y: -200, width: 1440, height: 900)
        let negOrigin = NSAlert.centeredOrigin(for: CGSize(width: 400, height: 200), in: negativeScreen)
        #expect(negOrigin.x == -920)
        #expect(negOrigin.y == 267)

        let tiny = CGRect(x: 100, y: 50, width: 200, height: 150)
        let clamped = NSAlert.centeredOrigin(for: CGSize(width: 400, height: 300), in: tiny)
        #expect(clamped == tiny.origin)
    }

    @Test func rescuesModalAlertOffVirtualDisplay() throws {
        // Keep the test alert inside TestDisplay's screen when available so running tests
        // never flashes a modal on the user's real monitor.
        guard let container = (TestDisplay.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
            return
        }
        let padX = min(120, container.width * 0.1)
        let padY = min(120, container.height * 0.1)
        let target = CGRect(
            x: container.minX + padX,
            y: container.minY + padY,
            width: max(1, min(600, container.width - padX * 2)),
            height: max(1, min(420, container.height - padY * 2))
        )
        let alert = NSAlert()
        alert.messageText = "Test alert"
        alert.addButton(withTitle: "OK")

        var observedOrigin: CGPoint?
        var expectedOrigin: CGPoint?
        var rescuedDuringModal = false
        let dismiss = Timer(timeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard NSApp.modalWindow === alert.window, alert.window.isVisible else { return }
                observedOrigin = alert.window.frame.origin
                expectedOrigin = NSAlert.centeredOrigin(for: alert.window.frame.size, in: target)
                timer.invalidate()
                alert.buttons.first?.performClick(nil)
            }
        }
        // Only in `.modalPanel` mode so the timer cannot fire before `runModal()` starts.
        RunLoop.main.add(dismiss, forMode: .modalPanel)
        defer { dismiss.invalidate() }

        let response = alert.runModalKeepingOffVirtualDisplay(
            needsRescue: { window in
                let expected = NSAlert.centeredOrigin(for: window.frame.size, in: target)
                let offTarget = abs(window.frame.origin.x - expected.x) > 1
                    || abs(window.frame.origin.y - expected.y) > 1
                if offTarget { rescuedDuringModal = true }
                return offTarget
            },
            // Return nil before the modal session starts so pre-positioning cannot mask a broken
            // post-`runModal()` rescue path.
            targetVisibleFrame: { NSApp.modalWindow === alert.window ? target : nil }
        )
        #expect(response == .alertFirstButtonReturn)
        #expect(rescuedDuringModal)
        let actual = try #require(observedOrigin)
        let expected = try #require(expectedOrigin)
        #expect(abs(actual.x - expected.x) <= 1)
        #expect(abs(actual.y - expected.y) <= 1)
    }

    @Test func modalAlertHandlesMissingTargetFrame() {
        let alert = NSAlert()
        alert.messageText = "Headless alert"
        alert.addButton(withTitle: "OK")
        let dismiss = Timer(timeInterval: 0.02, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard NSApp.modalWindow === alert.window else { return }
                timer.invalidate()
                alert.buttons.first?.performClick(nil)
            }
        }
        RunLoop.main.add(dismiss, forMode: .modalPanel)
        defer { dismiss.invalidate() }

        let response = alert.runModalKeepingOffVirtualDisplay(
            needsRescue: { _ in true },
            targetVisibleFrame: { nil }
        )
        #expect(response == .alertFirstButtonReturn)
    }
}
