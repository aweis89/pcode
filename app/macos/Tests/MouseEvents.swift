import AppKit
import Testing

extension NSWindow {
    /// Delivers a mouse event at `point` (window coordinates) before returning, so a test
    /// can check the state between a press and its release. The window must be ordered in.
    func sendMouse(_ type: NSEvent.EventType, at point: NSPoint) {
        guard let event = NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        else {
            Issue.record("could not make a mouse event")
            return
        }
        sendEvent(event)
    }
}
