import AppKit
import CoreGraphics

/// Synthetic input for the GUI Sandbox, delivered straight to one process.
///
/// Events go to the target with `CGEvent.postToPid`, not the system event stream, so
/// the user's pointer doesn't move and the key window (Pcode's composer, a terminal)
/// keeps its keyboard focus. Callers pass global points that are already clamped to
/// the virtual display (`VirtualDisplayGeometry.global(fromAgent:display:)`).
enum GUIInput {
    enum Button: String {
        case left, right, middle

        var cg: CGMouseButton {
            switch self {
            case .left: return .left
            case .right: return .right
            case .middle: return .center
            }
        }

        var events: (down: CGEventType, up: CGEventType, drag: CGEventType) {
            switch self {
            case .left: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
            case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
            case .middle: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
            }
        }
    }

    static func click(at point: CGPoint, pid: pid_t, button: Button = .left, clicks: Int = 1) {
        let types = button.events
        post(mouse(.mouseMoved, at: point, button: button.cg), to: pid)
        for state in 1...max(1, min(clicks, 3)) {
            for type in [types.down, types.up] {
                let event = mouse(type, at: point, button: button.cg)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(state))
                post(event, to: pid)
            }
        }
    }

    /// One of the user's own mouse events, as it happened.
    static func pointer(
        _ type: CGEventType, at point: CGPoint, pid: pid_t, button: Button, clicks: Int, flags: CGEventFlags
    ) {
        let event = mouse(type, at: point, button: button.cg)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        event?.flags = flags
        post(event, to: pid)
    }

    /// One of the user's own key events: repeats, modifiers and layout included.
    static func forward(_ event: NSEvent, to pid: pid_t) { post(event.cgEvent?.copy(), to: pid) }

    static func drag(from start: CGPoint, to end: CGPoint, pid: pid_t, button: Button = .left, steps: Int = 12) {
        let types = button.events
        post(mouse(types.down, at: start, button: button.cg), to: pid)
        let count = max(1, steps)
        for step in 1...count {
            let t = CGFloat(step) / CGFloat(count)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            post(mouse(types.drag, at: point, button: button.cg), to: pid)
        }
        post(mouse(types.up, at: end, button: button.cg), to: pid)
    }

    /// Positive `dy` scrolls the content down (toward the end), as a trackpad swipe up does.
    static func scroll(at point: CGPoint, pid: pid_t, dx: Int, dy: Int) {
        let clamp = { (value: Int) in Int32(max(-4000, min(4000, value))) }
        let event = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: -clamp(dy), wheel2: -clamp(dx), wheel3: 0
        )
        event?.location = point
        post(event, to: pid)
    }

    static func type(_ text: String, pid: pid_t) {
        let units = Array(text.utf16)
        // CGEvent carries at most 20 UTF-16 units per event.
        var index = 0
        while index < units.count {
            var end = min(index + 20, units.count)
            // Don't split a surrogate pair across events.
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            let chunk = Array(units[index..<end])
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                chunk.withUnsafeBufferPointer { buffer in
                    event?.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                }
                post(event, to: pid)
            }
            index = end
        }
    }

    static func press(_ key: CGKeyCode, flags: CGEventFlags = [], pid: pid_t) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = flags
            post(event, to: pid)
        }
    }

    private static func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton) -> CGEvent? {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    }

    private static func post(_ event: CGEvent?, to pid: pid_t) {
        event?.postToPid(pid)
    }

    // MARK: Key names (pure, for tests)

    static let keyCodes: [String: CGKeyCode] = {
        var codes: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
            "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
            "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39, ",": 43, ".": 47,
            "/": 44, "`": 50,
        ]
        let letters: [(String, CGKeyCode)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7),
            ("c", 8), ("v", 9), ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15),
            ("y", 16), ("t", 17), ("o", 31), ("u", 32), ("i", 34), ("p", 35), ("l", 37),
            ("j", 38), ("k", 40), ("n", 45), ("m", 46),
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("9", 25),
            ("7", 26), ("8", 28), ("0", 29),
        ]
        for (name, code) in letters { codes[name] = code }
        let functionKeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (index, code) in functionKeys.enumerated() { codes["f\(index + 1)"] = code }
        return codes
    }()

    static func keyCode(_ name: String) -> CGKeyCode? {
        if name == " " { return keyCodes["space"] }
        var key = name.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "")
        if key.hasPrefix("arrow") { key.removeFirst("arrow".count) }
        return keyCodes[key]
    }

    /// Modifier names to flags, or the first unknown name.
    static func flags(_ modifiers: [String]) -> Result<CGEventFlags, VirtualDisplayError> {
        var flags: CGEventFlags = []
        for name in modifiers {
            switch name.lowercased() {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt", "opt": flags.insert(.maskAlternate)
            case "control", "ctrl": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return .failure(.init(description: "Unknown modifier \"\(name)\"; use cmd, shift, option, control or fn."))
            }
        }
        return .success(flags)
    }
}
