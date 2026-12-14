import AppKit
import WebKit

/// Real AppKit input events for the agent, handed straight to a `WKWebView`.
///
/// WebKit turns these into DOM events with `isTrusted === true`, which sites that ignore
/// script-dispatched input (React-heavy apps, payment forms, anything gated on a real
/// gesture) accept. The events go to the view's own responder methods, never through
/// `NSApp.sendEvent`, the window, or Quartz: the user's cursor doesn't move, the window
/// doesn't activate, and the first responder (the user's terminal) keeps keyboard focus.
///
/// Constraint: WebKit needs the view in a window to map an event's location, so a tab whose
/// view isn't installed (a background tab) can't use this; callers fall back to JS events.
@MainActor
enum PCodeBrowserNativeInput {
    /// Top-level viewport geometry the bridge reports alongside a target point.
    struct Viewport {
        /// `visualViewport.offsetLeft/Top`: where a pinch-zoomed visual viewport sits.
        var offsetX: Double = 0
        var offsetY: Double = 0

        init(offsetX: Double = 0, offsetY: Double = 0) {
            self.offsetX = offsetX
            self.offsetY = offsetY
        }

        init(_ raw: [String: Any]?) {
            offsetX = (raw?["offset_x"] as? NSNumber)?.doubleValue ?? 0
            offsetY = (raw?["offset_y"] as? NSNumber)?.doubleValue ?? 0
        }
    }

    /// Why native input can't reach `view` right now, or nil when it can.
    static func unavailableReason(_ view: WKWebView) -> String? {
        guard let window = view.window else {
            return "the tab's view isn't in a window (a background tab)"
        }
        if window.windowNumber <= 0 { return "the tab's window isn't on screen" }
        if window.attachedSheet != nil { return "a sheet is open on the window" }
        if view.isHiddenOrHasHiddenAncestor { return "the tab's view is hidden" }
        if view.bounds.width < 1 || view.bounds.height < 1 { return "the tab's view has no size" }
        return nil
    }

    /// Maps top-level viewport CSS pixels to `view`'s own coordinates, accounting for page zoom
    /// and magnification. Nil when the point falls outside the view.
    static func viewPoint(css: CGPoint, viewport: Viewport, in view: WKWebView) -> CGPoint? {
        let scale = view.pageZoom * view.magnification
        let x = (css.x - viewport.offsetX) * scale
        let y = (css.y - viewport.offsetY) * scale
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < view.bounds.width, y < view.bounds.height else { return nil }
        return CGPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
    }

    static func moveMouse(_ view: WKWebView, to point: CGPoint) {
        guard let event = mouseEvent(.mouseMoved, at: point, in: view, clickCount: 0) else { return }
        view.mouseMoved(with: event)
    }

    /// A left click (down, then up) at `point` in view coordinates.
    static func click(_ view: WKWebView, at point: CGPoint) {
        guard let down = mouseEvent(.leftMouseDown, at: point, in: view, clickCount: 1),
              let up = mouseEvent(.leftMouseUp, at: point, in: view, clickCount: 1)
        else { return }
        view.mouseDown(with: down)
        view.mouseUp(with: up)
    }

    /// Types `text` one character at a time as key down/up pairs. WebKit interprets each into
    /// an `insertText:` (or a newline) for whatever element has focus in the page.
    static func type(_ view: WKWebView, text: String) {
        for character in text {
            let chars = character == "\n" ? "\r" : String(character)
            key(view, characters: chars)
        }
    }

    static func pressReturn(_ view: WKWebView) { key(view, characters: "\r") }

    /// Backspace: clears a selection the bridge made, for typing an empty string.
    static func pressDelete(_ view: WKWebView) { key(view, characters: "\u{7f}") }

    // MARK: - Events

    private static var eventNumber = 0

    private static func mouseEvent(
        _ type: NSEvent.EventType,
        at point: CGPoint,
        in view: WKWebView,
        clickCount: Int
    ) -> NSEvent? {
        guard let window = view.window else { return nil }
        eventNumber += 1
        return NSEvent.mouseEvent(
            with: type,
            location: view.convert(point, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: type == .leftMouseDown ? 1 : 0
        )
    }

    private static func key(_ view: WKWebView, characters: String) {
        guard let window = view.window else { return }
        let (code, shifted) = keyCode(for: characters)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: shifted ? [.shift] : [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: code
            ) else { continue }
            if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
    }

    /// The ANSI virtual key code for a character, so `KeyboardEvent.code` reads like a real
    /// keyboard's; characters with no key of their own get an unassigned code ("Unidentified").
    static func keyCode(for characters: String) -> (code: UInt16, shifted: Bool) {
        if let code = specialKeys[characters] { return (code, false) }
        guard characters.count == 1, let char = characters.first else { return (unassignedKey, false) }
        if let code = keys[char] { return (code, false) }
        if let base = shiftedKeys[char], let code = keys[base] { return (code, true) }
        if char.isUppercase, let lower = char.lowercased().first, let code = keys[lower] { return (code, true) }
        return (unassignedKey, false)
    }

    private static let unassignedKey: UInt16 = 0x7F
    private static let specialKeys: [String: UInt16] = ["\r": 0x24, "\t": 0x30, "\u{7f}": 0x33]
    private static let keys: [Character: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, " ": 0x31, "`": 0x32,
    ]
    private static let shiftedKeys: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9",
        ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",",
        ">": ".", "?": "/", "~": "`",
    ]
}
