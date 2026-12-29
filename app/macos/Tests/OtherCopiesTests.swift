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
            screens: screens, mouse: CGPoint(x: 4500, y: -500), preferred: 2, main: 2) == 0)

        // Mouse on a physical display wins over main/preferred.
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 2000, y: 500), preferred: 0, main: 0) == 1)

        // Mouse on virtual display falls back to physical preferred, then physical main.
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 4500, y: -500), preferred: 1, main: 0) == 1)
        #expect(NSScreen.preferredPhysicalIndex(
            screens: screens, mouse: CGPoint(x: 4500, y: -500), preferred: 2, main: 1) == 1)

        // Headless fallback: only virtual display connected.
        #expect(NSScreen.preferredPhysicalIndex(
            screens: [(sandbox, true)], mouse: .zero, preferred: 0, main: 0) == 0)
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
        let container = try #require((TestDisplay.screen ?? NSScreen.main)?.visibleFrame)
        let target = CGRect(
            x: container.minX + 120,
            y: container.minY + 120,
            width: min(600, max(320, container.width - 240)),
            height: min(420, max(240, container.height - 240))
        )
        let alert = NSAlert()
        alert.messageText = "Test alert"
        alert.addButton(withTitle: "OK")

        var observedOrigin: CGPoint?
        var expectedOrigin: CGPoint?
        let dismiss = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                observedOrigin = alert.window.frame.origin
                expectedOrigin = NSAlert.centeredOrigin(for: alert.window.frame.size, in: target)
                alert.buttons.first?.performClick(nil)
            }
        }
        RunLoop.main.add(dismiss, forMode: .modalPanel)
        RunLoop.main.add(dismiss, forMode: .common)
        defer { dismiss.invalidate() }

        let response = alert.runModalKeepingOffVirtualDisplay(
            needsRescue: { window in
                let expected = NSAlert.centeredOrigin(for: window.frame.size, in: target)
                return abs(window.frame.origin.x - expected.x) > 1
                    || abs(window.frame.origin.y - expected.y) > 1
            },
            targetVisibleFrame: { target }
        )
        #expect(response == .alertFirstButtonReturn)
        let actual = try #require(observedOrigin)
        let expected = try #require(expectedOrigin)
        #expect(abs(actual.x - expected.x) <= 1)
        #expect(abs(actual.y - expected.y) <= 1)
    }
}
