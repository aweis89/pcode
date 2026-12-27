import AppKit
import Testing
@testable import Pcode

@MainActor struct DebugInputTests {
    /// Pressed directly, a button waits for a release that can't come, or does nothing.
    @Test func aClickReachesAButtonInABackgroundWindow() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let box = NSButton(checkboxWithTitle: "On", target: nil, action: nil)
        box.frame = CGRect(x: 0, y: 40, width: 100, height: 24)
        window.contentView?.addSubview(box)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].compactMap { type in
            NSEvent.mouseEvent(
                with: type, location: CGPoint(x: 10, y: 52), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        DebugInput.track(events, in: window)
        for _ in 0..<50 where box.state != .on { try await Task.sleep(for: .milliseconds(10)) }
        #expect(box.state == .on)
    }
}
