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
/// WebKit needs the view in a window to map an event's location. A tab whose view isn't in
/// one (a background tab, or a closed inspector's) borrows a `Stage` for the action: a window
/// that is never ordered on screen.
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

    /// Presses at `start`, drags through `steps` evenly spaced points, and releases at `end`
    /// (view coordinates): a pointer drag, as sortable lists and sliders expect.
    static func drag(_ view: WKWebView, from start: CGPoint, to end: CGPoint, steps: Int = 12) {
        guard let down = mouseEvent(.leftMouseDown, at: start, in: view, clickCount: 1) else { return }
        view.mouseDown(with: down)
        for step in 1...max(1, steps) {
            let t = CGFloat(step) / CGFloat(max(1, steps))
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            guard let moved = mouseEvent(.leftMouseDragged, at: point, in: view, clickCount: 1) else { return }
            view.mouseDragged(with: moved)
        }
        guard let up = mouseEvent(.leftMouseUp, at: end, in: view, clickCount: 1) else { return }
        view.mouseUp(with: up)
    }

    /// Types `text` by sending US-layout characters as real key down/up pairs (so `keydown`,
    /// `beforeinput`, `input`, and `keyup` all fire with `isTrusted === true`) and committing
    /// anything outside the US layout (accented letters, symbols, emoji, CJK) via the view's
    /// text input client (`insertText:replacementRange:`), matching how macOS input methods and
    /// the Character Viewer insert text without a bogus key code.
    ///
    /// Because WebKit queues `keyDown`/`keyUp` events asynchronously in UIProcess while
    /// `insertText:` commits ahead of that queue, callers pass a `flush` hook (receiving how
    /// many keystrokes were just queued, or `0` after a committed text chunk) to drain WebKit's
    /// queue between segments so mixed ASCII and non-ASCII text stays in exact order. Returning
    /// `false` from `flush` stops remaining segments immediately (e.g. if access was revoked or
    /// focus moved mid-type).
    enum TypeSegment: Equatable {
        case keys([Keystroke])
        case text(String)
    }

    static func typeSegments(for text: String) -> [TypeSegment] {
        var segments: [TypeSegment] = []
        for character in text {
            let chars = (character == "\n" || character == "\r\n") ? "\r" : String(character)
            if let stroke = Keystroke(typing: chars) {
                if case .keys(var existing) = segments.last {
                    existing.append(stroke)
                    segments[segments.count - 1] = .keys(existing)
                } else {
                    segments.append(.keys([stroke]))
                }
            } else {
                if case .text(var existing) = segments.last {
                    existing.append(chars)
                    segments[segments.count - 1] = .text(existing)
                } else {
                    segments.append(.text(chars))
                }
            }
        }
        return segments
    }

    @discardableResult
    static func type(_ view: WKWebView, text: String, flush: (Int) async -> Bool = { _ in true }) async -> Bool {
        let segments = typeSegments(for: text)
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            switch segment {
            case .keys(let strokes):
                for stroke in strokes { key(view, stroke) }
                if !isLast, !(await flush(strokes.count)) { return false }
            case .text(let chunk):
                commitText(view, chunk)
                if !isLast, !(await flush(0)) { return false }
            }
        }
        return true
    }

    static func pressReturn(_ view: WKWebView) { key(view, Keystroke(typing: "\r")!) }

    /// Backspace: clears a selection the bridge made, for typing an empty string.
    static func pressDelete(_ view: WKWebView) { key(view, Keystroke(typing: "\u{7f}")!) }

    /// Sends one `browser_press` key combination.
    static func press(_ view: WKWebView, _ stroke: Keystroke) { key(view, stroke) }

    /// Inserts `text` through the view's text input client, as an input method commits it.
    static func commitText(_ view: WKWebView, _ text: String) {
        // WKWebView implements NSTextInputClient without declaring it, so call it directly.
        typealias InsertText = @convention(c) (AnyObject, Selector, AnyObject, NSRange) -> Void
        let selector = #selector(NSTextInputClient.insertText(_:replacementRange:))
        guard view.responds(to: selector) else { return }
        let insert = unsafeBitCast(view.method(for: selector), to: InsertText.self)
        insert(view, selector, text as NSString, NSRange(location: NSNotFound, length: 0))
    }

    // MARK: - Keys

    /// One key event's worth of AppKit fields.
    struct Keystroke: Equatable {
        var characters: String
        var charactersIgnoringModifiers: String
        var keyCode: UInt16
        var modifiers: NSEvent.ModifierFlags

        /// The keystroke that types `characters` on a US keyboard, or nil when no key does.
        init?(typing characters: String) {
            if let code = specialKeys[characters] {
                self.init(characters, characters, code, [])
                return
            }
            guard characters.count == 1, let char = characters.first else { return nil }
            if let code = keys[char] {
                self.init(characters, characters, code, [])
            } else if let base = shiftedKeys[char], let code = keys[base] {
                self.init(characters, String(base), code, [.shift])
            } else if char.isASCII, char.isUppercase, let lower = char.lowercased().first, let code = keys[lower] {
                self.init(characters, characters, code, [.shift])
            } else {
                return nil
            }
        }

        private init(_ characters: String, _ ignoring: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags) {
            self.characters = characters
            charactersIgnoringModifiers = ignoring
            keyCode = code
            self.modifiers = modifiers
        }

        /// A `browser_press` key like `Enter`, `Shift+Tab`, `Control+a` or `ArrowDown`.
        /// Throws a short reason when native input can't (or shouldn't) send it.
        static func parse(_ combo: String) throws(Unsupported) -> Keystroke {
            var parts: [String]
            // "Shift++" and a bare "+" name the plus key; keep empty modifiers so "++" / "+Shift++" fail.
            if combo == "+" {
                parts = ["+"]
            } else if combo.hasSuffix("++") {
                let prefix = combo.dropLast(2)
                parts = prefix.split(separator: "+", omittingEmptySubsequences: false).map(String.init) + ["+"]
            } else {
                parts = combo.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            }
            guard let name = parts.popLast(), !name.isEmpty else { throw Unsupported("the key is empty") }
            var modifiers: NSEvent.ModifierFlags = []
            for part in parts {
                switch part.lowercased() {
                case "shift": modifiers.insert(.shift)
                case "alt", "option": modifiers.insert(.option)
                case "control", "ctrl": modifiers.insert(.control)
                case "meta", "cmd", "command":
                    // A Command chord is a menu key equivalent; sent as a bare key down it could
                    // fall through to the window's responder chain.
                    throw Unsupported("Command shortcuts go through synthetic events")
                default: throw Unsupported("unknown modifier \(part)")
                }
            }
            var stroke: Keystroke
            if let named = namedKeys[name.lowercased()] {
                stroke = Keystroke(String(named.char), String(named.char), named.code, named.flags)
                if name.lowercased() == "tab", modifiers.contains(.shift) { stroke.characters = "\u{19}" }
            } else if name.count == 1, var typed = Keystroke(typing: name) {
                // Shift+a types "A", Shift+1 types "!", as a real Shift would.
                if modifiers.contains(.shift), let ch = name.first {
                    if ch.isASCII, ch.isLowercase {
                        let upper = name.uppercased()
                        typed.characters = upper
                        typed.charactersIgnoringModifiers = upper
                    } else if let shifted = shiftedOf[ch] {
                        typed.characters = String(shifted)
                    }
                }
                stroke = typed
            } else {
                throw Unsupported("no key on a US keyboard types \(name)")
            }
            stroke.modifiers.formUnion(modifiers)
            // Control+letter (and @ [ \ ] ^ _) sends the C0 control character, as AppKit does.
            if modifiers.contains(.control), name.count == 1,
               let ascii = name.uppercased().first?.asciiValue,
               (0x40...0x5F).contains(ascii) {
                stroke.characters = String(UnicodeScalar(ascii - 0x40))
            }
            return stroke
        }

        struct Unsupported: Error, Equatable {
            let reason: String
            init(_ reason: String) { self.reason = reason }
        }
    }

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
            pressure: type == .leftMouseDown || type == .leftMouseDragged ? 1 : 0
        )
    }

    private static func key(_ view: WKWebView, _ stroke: Keystroke) {
        guard let window = view.window else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: stroke.modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: stroke.characters,
                charactersIgnoringModifiers: stroke.charactersIgnoringModifiers,
                isARepeat: false,
                keyCode: stroke.keyCode
            ) else { continue }
            if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
    }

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
    private static let shiftedOf: [Character: Character] = Dictionary(
        uniqueKeysWithValues: shiftedKeys.map { ($1, $0) }
    )

    /// `KeyboardEvent.key` names (lowercased) to the character AppKit reports, the key code,
    /// and the flags a real keyboard adds (function keys carry `.function`; arrows also
    /// `.numericPad`).
    private static let namedKeys: [String: (char: Character, code: UInt16, flags: NSEvent.ModifierFlags)] = {
        func fn(_ scalar: Int) -> Character { Character(Unicode.Scalar(UInt32(scalar))!) }
        var table: [String: (char: Character, code: UInt16, flags: NSEvent.ModifierFlags)] = [
            "enter": ("\r", 0x24, []), "return": ("\r", 0x24, []), "tab": ("\t", 0x30, []),
            "space": (" ", 0x31, []), " ": (" ", 0x31, []),
            "backspace": ("\u{7f}", 0x33, []), "escape": ("\u{1b}", 0x35, []), "esc": ("\u{1b}", 0x35, []),
            "delete": (fn(NSDeleteFunctionKey), 0x75, [.function]),
            "home": (fn(NSHomeFunctionKey), 0x73, [.function]), "end": (fn(NSEndFunctionKey), 0x77, [.function]),
            "pageup": (fn(NSPageUpFunctionKey), 0x74, [.function]),
            "pagedown": (fn(NSPageDownFunctionKey), 0x79, [.function]),
            "arrowleft": (fn(NSLeftArrowFunctionKey), 0x7B, [.function, .numericPad]),
            "arrowright": (fn(NSRightArrowFunctionKey), 0x7C, [.function, .numericPad]),
            "arrowdown": (fn(NSDownArrowFunctionKey), 0x7D, [.function, .numericPad]),
            "arrowup": (fn(NSUpArrowFunctionKey), 0x7E, [.function, .numericPad]),
        ]
        let fCodes: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]
        for (index, code) in fCodes.enumerated() {
            table["f\(index + 1)"] = (fn(NSF1FunctionKey + index), code, [.function])
        }
        return table
    }()

    // MARK: - Stage

    /// A window lent to a web view that has none, so WebKit can place native events. It is
    /// never ordered on screen, never key, and holds one view. Leases are counted per view;
    /// the last one gives the view back to the superview it came from (when that's still
    /// alive) or leaves it unattached, unless the UI took it meanwhile (the user switched to
    /// the tab), in which case it stays where the UI put it.
    @MainActor
    final class Stage {
        /// The size a never-shown view gets (it has none of its own).
        static let defaultSize = NSSize(width: 1280, height: 800)

        private static var active: [ObjectIdentifier: Stage] = [:]

        fileprivate let window: NSWindow
        private let view: WKWebView
        private weak var previousSuperview: NSView?
        private let previousFrame: NSRect
        private let previousTranslates: Bool
        private var leases = 1
        private var abandoned = false

        /// Mounts `view` in a stage when it has no window. Nil when it already has one (it
        /// doesn't need a stage) and so nothing to release.
        static func lease(_ view: WKWebView) -> Lease? {
            let id = ObjectIdentifier(view)
            if let stage = active[id] {
                if view.superview === stage.window.contentView {
                    stage.leases += 1
                    return Lease(stage, resizedFromEmpty: false)
                }
                // The UI took `view` out of `stage`. If it's in a real window, no stage is
                // needed; if detached again, retire the stale stage and mount a fresh one.
                if view.window != nil { return nil }
                stage.abandon()
                active.removeValue(forKey: id)
            }
            guard view.window == nil else { return nil }
            let wasEmpty = view.frame.size.width < 1 || view.frame.size.height < 1
            let stage = Stage(view)
            active[id] = stage
            return Lease(stage, resizedFromEmpty: wasEmpty)
        }

        /// True while `view` is actually mounted in its stage window.
        static func isStaged(_ view: WKWebView) -> Bool {
            guard let stage = active[ObjectIdentifier(view)] else { return false }
            return view.superview === stage.window.contentView
        }

        private init(_ view: WKWebView) {
            self.view = view
            previousSuperview = view.superview
            previousFrame = view.frame
            previousTranslates = view.translatesAutoresizingMaskIntoConstraints
            var size = view.frame.size
            if size.width < 1 || size.height < 1 { size = Self.defaultSize }
            window = NSWindow(
                contentRect: NSRect(origin: CGPoint(x: -100_000, y: -100_000), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.transient, .ignoresCycle]
            window.ignoresMouseEvents = true
            window.acceptsMouseMovedEvents = true
            window.hasShadow = false
            let content = NSView(frame: NSRect(origin: .zero, size: size))
            window.contentView = content
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = content.bounds
            content.addSubview(view)
        }

        private func abandon() {
            abandoned = true
            window.contentView = nil
            window.close()
        }

        fileprivate func release() {
            guard !abandoned else { return }
            leases -= 1
            guard leases <= 0 else { return }
            if Self.active[ObjectIdentifier(view)] === self {
                Self.active.removeValue(forKey: ObjectIdentifier(view))
            }
            if view.superview === window.contentView {
                let size = view.frame.size
                view.removeFromSuperview()
                // Only reattach if the previous container is still empty (switching to another
                // tab in the UI fills that container with the other tab's web view).
                if let container = previousSuperview, container.subviews.isEmpty {
                    restore(in: container)
                } else {
                    // Unattached, but the next action keeps the size the page laid out at.
                    view.translatesAutoresizingMaskIntoConstraints = previousTranslates
                    view.setFrameSize(size)
                }
            }
            window.contentView = nil
            window.close()
        }

        /// Puts `view` back the way its container held it: by frame, or (the browser
        /// containers) with its edges pinned.
        private func restore(in container: NSView) {
            view.translatesAutoresizingMaskIntoConstraints = previousTranslates
            container.addSubview(view)
            guard !previousTranslates else {
                view.frame = previousFrame
                return
            }
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
    }

    /// One holder's claim on a `Stage`; release it exactly once.
    @MainActor
    final class Lease {
        private var stage: Stage?
        let resizedFromEmpty: Bool

        fileprivate init(_ stage: Stage, resizedFromEmpty: Bool) {
            self.stage = stage
            self.resizedFromEmpty = resizedFromEmpty
        }

        var hostWindow: NSWindow? { stage?.window }

        func owns(_ window: NSWindow) -> Bool { stage?.window === window }

        func release() {
            stage?.release()
            stage = nil
        }
    }
}
