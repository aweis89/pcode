import AppKit
import CoreGraphics

/// Synthetic input for the GUI Sandbox, delivered straight to one process.
///
/// Events go to the target with `CGEvent.postToPid`, not the system event stream, so
/// the user's pointer doesn't move and the key window (Pcode's composer, a terminal)
/// keeps its keyboard focus. Callers pass global points that are already clamped to
/// the virtual display (`VirtualDisplayGeometry.global(fromAgent:display:)`).
///
/// The window server doesn't route these, so a mouse event must name its window and where
/// in it it is (`address`): AppKit and Chromium both drop one that doesn't, without an error.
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

    /// Left buttons whose press was sent as a third click: the drag and the release are too.
    private static var renumbered: Set<Grip> = []

    /// Who takes a click in a Catalyst app in the background.
    enum Part {
        /// The toolbar, the window's buttons or a menu.
        case appKit
        /// A button of an alert, which takes no posted click at all.
        case alert(AXElement)
        /// What the app draws, in this global frame, and the window that is in.
        case uiKit(CGRect, GUIWindow)
    }

    /// Nil for any other app, whose clicks need nothing.
    private static func part(at point: CGPoint, pid: pid_t) -> Part? {
        guard AXElement.application(pid).isBackgroundCatalyst else { return nil }
        let windows = GUIWindow.onScreen(of: pid)
        // Any click while a menu is open is the menu's: beside it, it closes it.
        if windows.contains(where: \.isMenu) { return .appKit }
        guard let window = windows.first(where: { $0.frame.contains(point) }) else { return nil }
        guard let hit = AXElement.hit(at: point, pid: pid) else { return .uiKit(window.frame, window) }
        switch hit.catalystContent {
        case .content(let frame):
            let shown = frame.intersection(window.frame)
            return .uiKit(shown.isEmpty ? window.frame : shown, window)
        case .alert: return .alert(hit)
        case .frame: return .appKit
        }
    }

    /// What to send before a press, and the click count to press with.
    ///
    /// A Catalyst app in the background ignores a first left click and whatever is dragged from it:
    /// to AppKit it only brings the window forward. A third is let through, and UIKit, which counts
    /// for itself, takes it as one tap. (A second would be made up to a whole double click.) But it
    /// must follow a first click in UIKit's content, not one in the toolbar, and a release if a menu
    /// took the last one. Buttons do take a first click, so that one goes to the edge of the content
    /// and is let go well outside the window (a button allows for some 70 points), where nothing
    /// comes of it.
    static func press(_ count: Int, on part: Part?) -> (before: [(type: CGEventType, at: CGPoint)], state: Int64) {
        guard count == 1, case .uiKit(let content, _) = part else { return ([], Int64(count)) }
        let edge = CGPoint(x: content.minX + 4, y: content.midY)
        let outside = CGPoint(x: content.minX - 400, y: content.midY)
        return ([(.leftMouseUp, edge), (.leftMouseDown, edge), (.leftMouseUp, outside)], 3)
    }

    /// Send one press, drag or release, with the click count that the app will act on.
    private static func send(
        _ type: CGEventType, at point: CGPoint, pid: pid_t, button: Button, clicks: Int, flags: CGEventFlags = []
    ) {
        func post(_ type: CGEventType, at point: CGPoint, _ state: Int64, in window: GUIWindow? = nil) {
            let event = mouse(type, at: point, button: button.cg, pid: pid, in: window)
            event?.setIntegerValueField(.mouseEventClickState, value: state)
            event?.flags = flags
            self.post(event, to: pid)
        }
        let grip = Grip(pid: pid, button: Int64(button.cg.rawValue))
        guard type != .leftMouseDown else {
            // With ⌃ it is a right click, which gets through as it is.
            let part = clicks == 1 && !flags.contains(.maskControl) ? part(at: point, pid: pid) : nil
            if case .alert(let button) = part, button.actions.contains(kAXPressAction as String) {
                renumbered.remove(grip)
                _ = button.perform(kAXPressAction as String)
                return
            }
            let press = press(clicks, on: part)
            if press.before.isEmpty { renumbered.remove(grip) } else { renumbered.insert(grip) }
            // Another window may be in front of that edge.
            if case .uiKit(_, let window) = part { press.before.forEach { post($0.type, at: $0.at, 1, in: window) } }
            return post(type, at: point, press.state)
        }
        // A release that ends a drag has no count.
        post(type, at: point, clicks == 1 && renumbered.contains(grip) ? 3 : Int64(clicks))
        if type == .leftMouseUp { renumbered.remove(grip) }
    }

    static func click(at point: CGPoint, pid: pid_t, button: Button = .left, clicks: Int = 1) {
        let types = button.events
        post(mouse(.mouseMoved, at: point, button: button.cg, pid: pid), to: pid)
        for state in 1...max(1, min(clicks, 3)) {
            for type in [types.down, types.up] { send(type, at: point, pid: pid, button: button, clicks: state) }
        }
    }

    /// One of the user's own mouse events, as it happened.
    static func pointer(
        _ type: CGEventType, at point: CGPoint, pid: pid_t, button: Button, clicks: Int, flags: CGEventFlags
    ) {
        send(type, at: point, pid: pid, button: button, clicks: clicks, flags: flags)
    }

    /// One of the user's own key events: repeats, modifiers and layout included.
    static func forward(_ event: NSEvent, to pid: pid_t) {
        post(event.cgEvent?.copy(), to: pid)
        if event.type == .keyDown, event.modifierFlags.contains(.command) { letGo(of: event.keyCode, pid: pid) }
    }

    /// AppKit keeps the release of a key from an app while ⌘ is down. A Catalyst app then takes
    /// the key as still held, and drops the next press of it: after ⌘A, the first 20 characters
    /// of typed text, since those are sent as key 0, which is A.
    private static func letGo(of key: CGKeyCode, pid: pid_t) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
        event?.flags = []
        post(event, to: pid)
    }

    /// Positive `dy` scrolls the content down (toward the end), as a trackpad swipe up does.
    static func scroll(at point: CGPoint, pid: pid_t, dx: Int, dy: Int, flags: CGEventFlags = []) {
        let clamp = { (value: Int) in Int32(max(-4000, min(4000, value))) }
        let event = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: -clamp(dy), wheel2: -clamp(dx), wheel3: 0
        )
        event?.location = point
        event?.flags = flags
        address(event, at: point, pid: pid)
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
                event?.flags = []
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
        if flags.contains(.maskCommand) { letGo(of: key, pid: pid) }
    }

    /// Without modifiers unless given some: a new event starts with whatever the user is holding
    /// on the keyboard right now, and their ⌃ would make the agent's click a right click.
    static func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, pid: pid_t, in window: GUIWindow? = nil) -> CGEvent? {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = []
        address(event, at: point, pid: pid, in: window)
        return event
    }

    private struct Grip: Hashable {
        let pid: pid_t
        let button: Int64
    }
    /// The window each button is down in: a drag and its release belong to it, wherever they are.
    private static var grips: [Grip: CGWindowID] = [:]

    /// Undocumented fields: the event's window, and the window under the pointer (twice).
    private static let windowFields = [51, 91, 92].compactMap { CGEventField(rawValue: $0) }
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: SetWindowLocation? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let symbol = dlsym(skyLight, "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetWindowLocation.self)
    }()

    private static func address(_ event: CGEvent?, at point: CGPoint, pid: pid_t, in named: GUIWindow? = nil) {
        guard let event else { return }
        let downs: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let ups: Set<CGEventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
        let drags: Set<CGEventType> = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let grip = Grip(pid: pid, button: event.getIntegerValueField(.mouseEventButtonNumber))
        let windows = GUIWindow.onScreen(of: pid)
        let held = drags.contains(event.type) || ups.contains(event.type) ? grips[grip] : nil
        if ups.contains(event.type) { grips[grip] = nil }
        guard let window = named ?? windows.first(where: { $0.id == held }) ?? windows.first(where: { $0.frame.contains(point) }) else { return }
        if downs.contains(event.type) { grips[grip] = window.id }
        for field in windowFields { event.setIntegerValueField(field, value: Int64(window.id)) }
        setWindowLocation?(event, CGPoint(x: point.x - window.frame.minX, y: point.y - window.frame.minY))
    }

    private static func post(_ event: CGEvent?, to pid: pid_t) {
        event?.postToPid(pid)
    }

    /// The Shift key itself, for what follows keys rather than their flags.
    static func shift(down: Bool, pid: pid_t) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: down)
        event?.type = .flagsChanged
        event?.flags = down ? .maskShift : []
        post(event, to: pid)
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

/// An app's window as the window server lists it, front to back.
struct GUIWindow {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    var layer = 0

    /// A menu, popover or tooltip, which comes and goes above the app's windows.
    var isTransient: Bool { layer >= Int(CGWindowLevelForKey(.mainMenuWindow)) }

    var isMenu: Bool { layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) }

    static func onScreen(of pid: pid_t) -> [GUIWindow] { onScreen().filter { $0.pid == pid } }

    /// Every window on screen, front to back.
    static func onScreen() -> [GUIWindow] { list([.optionOnScreenOnly, .excludeDesktopElements]) }

    /// Minimized ones and those on other Spaces too.
    static func all(of pid: pid_t) -> [GUIWindow] { list([.optionAll]).filter { $0.pid == pid } }

    private static func list(_ options: CGWindowListOption) -> [GUIWindow] {
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { return nil }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            return GUIWindow(id: id, pid: pid, frame: frame, layer: layer)
        }
    }
}
