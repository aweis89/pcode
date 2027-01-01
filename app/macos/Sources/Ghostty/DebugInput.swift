import AppKit

/// Synthetic keyboard and mouse input for the debug socket. Events are real
/// `NSEvent`s sent through the window, so hit-testing, the responder chain
/// and key equivalents run as they do for a person.
enum DebugInput {
    typealias Reply = DebugCommands.Reply
    typealias Failure = DebugCommands.Failure

    // MARK: Keys

    /// US ANSI virtual key codes.
    static let keyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        " ": 49, "`": 50,
    ]

    /// Characters typed with Shift, and the key they are on.
    static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
        "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
        "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    static func function(_ key: Int) -> String {
        String(Character(UnicodeScalar(UInt32(key))!))
    }

    /// Keys by name: their key code and the characters they type.
    static let named: [String: (UInt16, String)] = {
        var keys: [String: (UInt16, String)] = [
            "enter": (36, "\r"), "return": (36, "\r"), "tab": (48, "\t"), "space": (49, " "),
            "esc": (53, "\u{1b}"), "escape": (53, "\u{1b}"), "backspace": (51, "\u{7f}"),
            "delete": (117, function(NSDeleteFunctionKey)),
            "up": (126, function(NSUpArrowFunctionKey)), "down": (125, function(NSDownArrowFunctionKey)),
            "left": (123, function(NSLeftArrowFunctionKey)), "right": (124, function(NSRightArrowFunctionKey)),
            "home": (115, function(NSHomeFunctionKey)), "end": (119, function(NSEndFunctionKey)),
            "pageup": (116, function(NSPageUpFunctionKey)), "pagedown": (121, function(NSPageDownFunctionKey)),
            "backslash": (42, "\\"), "minus": (27, "-"),
        ]
        let fkeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (index, code) in fkeys.enumerated() {
            keys["f\(index + 1)"] = (code, function(NSF1FunctionKey + index))
        }
        return keys
    }()

    struct Stroke {
        let keyCode: UInt16
        let chars: String
        let mods: NSEvent.ModifierFlags
        /// A named key whose characters are fixed rather than read from the layout.
        let fixed: Bool
    }

    static func modifiers(_ names: [String]) throws -> NSEvent.ModifierFlags {
        var mods: NSEvent.ModifierFlags = []
        for name in names where !name.isEmpty {
            switch name.lowercased() {
            case "ctrl", "control": mods.insert(.control)
            case "shift": mods.insert(.shift)
            case "alt", "opt", "option": mods.insert(.option)
            case "cmd", "command", "super": mods.insert(.command)
            default: throw Failure("unknown modifier \(name)")
            }
        }
        return mods
    }

    /// A stroke from a spec like `ctrl+a`, `cmd+shift+]`, `enter`, `ctrl++`.
    static func stroke(_ spec: String) throws -> Stroke {
        var parts = spec.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        var key = parts.removeLast()
        if key.isEmpty {
            // The key is "+" itself: "ctrl++" splits as ["ctrl", "", ""].
            key = "+"
            if parts.last == "" { parts.removeLast() }
        }
        return try stroke(key: key, mods: modifiers(parts))
    }

    static func stroke(key: String, mods: NSEvent.ModifierFlags) throws -> Stroke {
        if key.lowercased() == "plus" { return try stroke(key: "+", mods: mods) }
        if key.count > 1, let (code, chars) = named[key.lowercased()] {
            return Stroke(keyCode: code, chars: chars, mods: mods, fixed: true)
        }
        guard key.count == 1, let char = key.first else { throw Failure("unknown key \(key)") }
        if char == "\n" || char == "\r" { return try stroke(key: "enter", mods: mods) }
        if char == "\t" { return try stroke(key: "tab", mods: mods) }
        var mods = mods
        var base = char
        if let unshifted = shifted[char] {
            base = unshifted
            mods.insert(.shift)
        } else if char.isLetter, char.isUppercase {
            base = Character(char.lowercased())
            mods.insert(.shift)
        }
        guard let code = keyCodes[base] else { throw Failure("no key code for \(key)") }
        return Stroke(keyCode: code, chars: String(base), mods: mods, fixed: false)
    }

    static func keyEvents(_ stroke: Stroke, window: NSWindow) -> [NSEvent] {
        func make(_ type: NSEvent.EventType, _ chars: String, _ ignoring: String) -> NSEvent? {
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: stroke.mods,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: ignoring,
                isARepeat: false, keyCode: stroke.keyCode)
        }
        var chars = stroke.chars
        var ignoring = stroke.chars
        if !stroke.fixed, let probe = make(.keyDown, stroke.chars, stroke.chars) {
            // What the key types with these modifiers, per the keyboard layout
            // (ctrl+a is "\u{1}"); AppKit's "ignoring modifiers" still applies Shift.
            chars = probe.characters(byApplyingModifiers: stroke.mods) ?? chars
            ignoring = probe.characters(byApplyingModifiers: stroke.mods.intersection(.shift)) ?? ignoring
        }
        return [make(.keyDown, chars, ignoring), make(.keyUp, chars, ignoring)].compactMap { $0 }
    }

    /// Sends a key event as `NSApplication` would: key equivalents first.
    /// The faithful path needs the window to be key in the active app; when it
    /// is not (the app is behind another), the window gets the event directly.
    static func deliverKey(_ event: NSEvent, to window: NSWindow) {
        if NSApp.isActive, window.isKeyWindow {
            NSApp.sendEvent(event)
            return
        }
        // `NSApp.sendEvent` would have run this first, as a local event monitor.
        if MainActor.assumeIsolated({ QuickKeys.shared.intercept(event, in: window) }) { return }
        if event.type == .keyDown,
           MainActor.assumeIsolated({ LiveBrowserSurface.onScreen.allObjects.contains { $0.pageShortcut(event) } }) { return }
        if event.type == .keyDown,
           PickerKeyMonitor.running.allObjects.contains(where: { $0.handle(event) == nil }) { return }
        if event.type == .keyDown, !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if window.performKeyEquivalent(with: event) { return }
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        }
        window.sendEvent(event)
    }

    /// Runs `steps` one after another, `gap` seconds apart, then `done`.
    static func play(_ steps: [() -> Void], gap: Double, done: @escaping () -> Void) {
        guard let first = steps.first, DebugSocket.allowsInput else {
            DispatchQueue.main.asyncAfter(deadline: .now() + gap, execute: done)
            return
        }
        first()
        DispatchQueue.main.asyncAfter(deadline: .now() + gap) {
            play(Array(steps.dropFirst()), gap: gap, done: done)
        }
    }

    /// The window input goes to, focusing `surface` first if one is named.
    static func keyTarget(_ args: [String: Any]) throws -> NSWindow {
        if let id = args["surface"] as? String {
            let view = try DebugCommands.surface(id)
            guard let window = view.window else { throw Failure("surface is not in a window") }
            if window.firstResponder !== view { window.makeFirstResponder(view) }
            return window
        }
        return try DebugCommands.window(args)
    }

    static func keyReply(_ window: NSWindow) -> [String: Any] {
        var body: [String: Any] = ["window_key": window.isKeyWindow, "app_active": NSApp.isActive]
        if let view = window.firstResponder as? Ghostty.SurfaceView {
            body["first_responder"] = DebugCommands.shortID(view)
        } else if let responder = window.firstResponder {
            body["first_responder"] = String(describing: type(of: responder))
        }
        return body
    }

    /// A modifier pressed and let go on its own (`tap:ctrl`), for Quick Keys.
    private static func tap(_ flags: NSEvent.ModifierFlags, in window: NSWindow) {
        let codes: [(NSEvent.ModifierFlags, UInt16)] = [(.control, 59), (.command, 55), (.option, 58), (.shift, 56)]
        guard let code = codes.first(where: { flags.contains($0.0) })?.1 else { return }
        for held in [flags, []] {
            guard let event = NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: held,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)
            else { return }
            NSApp.sendEvent(event)  // Runs local monitors even while the app is in the background.
        }
    }

    /// `keys`: strokes like `["ctrl+a", "\\"]`, or one string of them split on spaces.
    static func keys(_ args: [String: Any], _ reply: @escaping Reply) throws {
        let specs: [String]
        if let list = args["keys"] as? [String] {
            specs = list
        } else if let text = args["keys"] as? String {
            specs = text.split(separator: " ").map(String.init)
        } else {
            throw Failure("key needs keys")
        }
        let window = try keyTarget(args)
        let gap = (args["gap"] as? NSNumber)?.doubleValue ?? 0.05
        let steps = try specs.map { spec -> () -> Void in
            if spec.hasPrefix("tap:") {
                let flags = try modifiers([String(spec.dropFirst(4))])
                return { tap(flags, in: window) }
            }
            let stroke = try stroke(spec)
            return { keyEvents(stroke, window: window).forEach { deliverKey($0, to: window) } }
        }
        play(steps, gap: gap) { reply(keyReply(window)) }
    }

    /// `text`: typed one key at a time; characters with no key are inserted as text.
    static func typeText(_ args: [String: Any], _ reply: @escaping Reply) throws {
        guard let text = args["text"] as? String else { throw Failure("type needs text") }
        let window = try keyTarget(args)
        let gap = (args["gap"] as? NSNumber)?.doubleValue ?? 0.01
        let steps: [() -> Void] = text.map { char in
            if let stroke = try? stroke(key: String(char), mods: []) {
                return { keyEvents(stroke, window: window).forEach { deliverKey($0, to: window) } }
            }
            return {
                (window.firstResponder as? NSTextInputClient)?
                    .insertText(String(char), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
        play(steps, gap: gap) { reply(keyReply(window)) }
    }

    // MARK: Mouse

    private static var eventNumber = 0

    static func mouseEvent(
        _ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow,
        mods: NSEvent.ModifierFlags = [], clicks: Int = 1
    ) -> NSEvent? {
        eventNumber += 1
        let pressed: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseDragged, .rightMouseDown, .rightMouseDragged]
        return NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: mods,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber, clickCount: clicks,
            pressure: pressed.contains(type) ? 1 : 0)
    }

    /// The view a point in `window` hits.
    static func hitView(_ point: NSPoint, in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        let root = content.superview ?? content
        return root.hitTest(root.convert(point, from: nil))
    }

    /// Moves the pointer: AppKit sends `mouseMoved` through tracking areas,
    /// which a synthetic event can't reach, so the view under it gets it directly.
    static func hover(_ point: NSPoint, in window: NSWindow, mods: NSEvent.ModifierFlags) {
        guard let view = hitView(point, in: window),
              let event = mouseEvent(.mouseMoved, at: point, in: window, mods: mods) else { return }
        view.mouseMoved(with: event)
    }

    /// Sends a button or drag event. In the key window of the active app it
    /// goes through the window, as a real click does. Otherwise AppKit would
    /// spend the first click on activating the window (terminals don't accept
    /// first mouse), and activating would take focus from the user, so the
    /// press goes straight to the view under it, and the drags and release to
    /// that same view, as AppKit routes them after a press.
    static func sendMouse(_ event: NSEvent?, in window: NSWindow, pressed target: inout NSView?) {
        guard let event else { return }
        if NSApp.isActive, window.isKeyWindow {
            window.sendEvent(event)
            return
        }
        // SwiftUI recognizes taps and buttons from the window's event stream, not
        // from `mouseDown` on the hit view, so its content takes the window path.
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            let hit = hitView(event.locationInWindow, in: window)
            target = hit.map(inSwiftUI) == true ? nil : hit
            if target == nil { window.sendEvent(event); return }
        } else if target == nil {
            window.sendEvent(event)
            return
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if event.type == .leftMouseDown { target?.mouseDown(with: event) } else { target?.rightMouseDown(with: event) }
        case .leftMouseDragged: target?.mouseDragged(with: event)
        case .leftMouseUp: target?.mouseUp(with: event)
        case .rightMouseUp: target?.rightMouseUp(with: event)
        default: window.sendEvent(event)
        }
    }

    /// Whether a press at `point` is for a button, a slider or another control in a window that
    /// isn't in use, which `track` has to send.
    private static func isControl(at point: NSPoint, in window: NSWindow) -> Bool {
        guard !(NSApp.isActive && window.isKeyWindow), let hit = hitView(point, in: window) else { return false }
        return hit is NSControl && !inSwiftUI(hit)
    }

    /// Send a whole press to a control. AppKit may follow it inside `mouseDown`, reading the
    /// rest from the queue, or return at once and take the rest as it comes, so do both: queue
    /// the rest first, then send on whatever is still there.
    static func track(_ events: [NSEvent], in window: NSWindow) {
        guard let down = events.first else { return }
        for event in events.dropFirst() { NSApp.postEvent(event, atStart: false) }
        window.sendEvent(down)
        while let left = NSApp.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp], until: .distantPast, inMode: .eventTracking, dequeue: true) {
            window.sendEvent(left)
        }
    }

    /// Whether `view` is drawn by SwiftUI rather than being an AppKit view it
    /// hosts (a terminal, a text view), which takes its events directly.
    private static func inSwiftUI(_ view: NSView) -> Bool {
        if view is Ghostty.SurfaceView || view is NSText { return false }
        var cursor: NSView? = view
        while let current = cursor {
            let name = String(describing: type(of: current))
            if name.contains("PlatformViewHost") { return false }
            // By ancestry: a hosting view is often subclassed, to accept a first click say.
            if sequence(first: type(of: current) as AnyClass, next: { $0.superclass() })
                .contains(where: { String(describing: $0).hasPrefix("NSHostingView") }) { return true }
            cursor = current.superview
        }
        return false
    }

    static func mods(_ args: [String: Any]) throws -> NSEvent.ModifierFlags {
        guard let spec = args["mods"] as? String, !spec.isEmpty else { return [] }
        return try modifiers(spec.split(separator: "+").map(String.init))
    }

    /// What ended up under the point: the terminal, and its selection.
    static func mouseReply(_ point: NSPoint, in window: NSWindow) -> [String: Any] {
        var body: [String: Any] = keyReply(window)
        var cursor = hitView(point, in: window)
        while let view = cursor, !(view is Ghostty.SurfaceView) { cursor = view.superview }
        if let surface = cursor as? Ghostty.SurfaceView {
            body["surface"] = DebugCommands.shortID(surface)
            body["selection"] = (try? DebugCommands.readText(surface, scope: "selection")) ?? ""
        } else {
            body["hit"] = hitView(point, in: window).map { String(describing: type(of: $0)) } ?? NSNull()
        }
        return body
    }

    static func click(_ args: [String: Any], _ reply: @escaping Reply) throws {
        let (window, x, y) = try DebugCommands.target(args)
        let point = try DebugCommands.windowPoint(x, y, in: window)
        let mods = try self.mods(args)
        let right = args["button"] as? String == "right"
        let count = max(1, min(3, args["count"] as? Int ?? 1))
        let (down, up): (NSEvent.EventType, NSEvent.EventType) =
            right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        var pressed: NSView?
        var steps: [() -> Void] = [{ hover(point, in: window, mods: mods) }]
        for clicks in 1...count {
            steps.append {
                if !right, isControl(at: point, in: window) {
                    return track([down, up].compactMap {
                        mouseEvent($0, at: point, in: window, mods: mods, clicks: clicks)
                    }, in: window)
                }
                for type in [down, up] {
                    sendMouse(mouseEvent(type, at: point, in: window, mods: mods, clicks: clicks),
                              in: window, pressed: &pressed)
                }
            }
        }
        play(steps, gap: 0.03) { reply(mouseReply(point, in: window)) }
    }

    /// `from`/`to` as points (or `from_cell`/`to_cell` of `surface`).
    static func drag(_ args: [String: Any], _ reply: @escaping Reply) throws {
        guard args["from"] != nil || args["from_cell"] != nil, args["to"] != nil || args["to_cell"] != nil else {
            throw Failure("drag needs from (or from_cell) and to (or to_cell)")
        }
        let (window, x1, y1) = try DebugCommands.target(args, key: "from")
        let (_, x2, y2) = try DebugCommands.target(args, key: "to")
        let start = try DebugCommands.windowPoint(x1, y1, in: window)
        let end = try DebugCommands.windowPoint(x2, y2, in: window)
        let mods = try self.mods(args)
        let count = max(1, args["steps"] as? Int ?? 12)
        var pressed: NSView?
        func send(_ type: NSEvent.EventType, _ point: NSPoint) {
            sendMouse(mouseEvent(type, at: point, in: window, mods: mods), in: window, pressed: &pressed)
        }
        let points = (1...count).map { step in
            let t = CGFloat(step) / CGFloat(count)
            return NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        }
        if isControl(at: start, in: window) {
            let gesture = [(NSEvent.EventType.leftMouseDown, start)] + points.map { (.leftMouseDragged, $0) } + [(.leftMouseUp, end)]
            track(gesture.compactMap { mouseEvent($0.0, at: $0.1, in: window, mods: mods) }, in: window)
            return reply(mouseReply(start, in: window))
        }
        var steps: [() -> Void] = [
            { hover(start, in: window, mods: mods) },
            { send(.leftMouseDown, start) },
        ]
        for point in points { steps.append { send(.leftMouseDragged, point) } }
        steps.append { send(.leftMouseUp, end) }
        play(steps, gap: (args["gap"] as? NSNumber)?.doubleValue ?? 0.016) {
            reply(mouseReply(start, in: window))
        }
    }

    static func move(_ args: [String: Any], _ reply: Reply) throws {
        let (window, x, y) = try DebugCommands.target(args)
        let point = try DebugCommands.windowPoint(x, y, in: window)
        hover(point, in: window, mods: try mods(args))
        reply(mouseReply(point, in: window))
    }

    /// Private CoreGraphics call: with a window ID set, AppKit takes an event's
    /// location from here rather than from `CGEvent.location`.
    private static let setWindowLocation: (@convention(c) (CGEvent, CGPoint) -> Void)? =
        dlsym(dlopen(nil, RTLD_NOW), "CGEventSetWindowLocation").map {
            unsafeBitCast($0, to: (@convention(c) (CGEvent, CGPoint) -> Void).self)
        }

    /// A two-finger trackpad swipe of `dx` and `dy` points (negative: fingers move left and up), sent
    /// as began/changed/ended precise scroll events through `NSApp.sendEvent`, so local
    /// event monitors (sidebar and navigation swipes) see it as they would a real one.
    /// Replies with the swipe region that claimed it and the focused workspace surface.
    static func swipe(_ args: [String: Any], _ reply: @escaping Reply) throws {
        let (window, x, y) = try DebugCommands.target(args)
        let point = try DebugCommands.windowPoint(x, y, in: window)
        let dy = CGFloat((args["dy"] as? NSNumber)?.doubleValue ?? 0)
        let dx = CGFloat((args["dx"] as? NSNumber)?.doubleValue ?? (dy == 0 ? -200 : 0))
        let count = max(1, args["steps"] as? Int ?? 10)
        let screen = window.convertPoint(toScreen: point)
        let location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.height ?? 0) - screen.y)
        var region: Any = NSNull()
        func send(phase: Int64, dx: CGFloat = 0, dy: CGFloat = 0) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return }
            cg.location = location
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
            // The window ID field; without it the NSEvent has no window and monitors skip it.
            // With it, AppKit reads the window-local location (top-left origin) instead.
            if let field = CGEventField(rawValue: 51) { cg.setIntegerValueField(field, value: Int64(window.windowNumber)) }
            setWindowLocation?(cg, CGPoint(x: point.x, y: window.frame.height - point.y))
            guard let event = NSEvent(cgEvent: cg) else { return }
            if phase == 1 {
                region = MainActor.assumeIsolated {
                    SwipeRegion.region(at: event).map { String(describing: $0.kind) }
                } ?? NSNull()
            }
            NSApp.sendEvent(event)
        }
        var steps: [() -> Void] = [{ hover(point, in: window, mods: []) }, { send(phase: 1) }]
        for _ in 0..<count { steps.append { send(phase: 2, dx: dx / CGFloat(count), dy: dy / CGFloat(count)) } }
        steps.append { send(phase: 4) }
        play(steps, gap: 0.016) {
            var body = mouseReply(point, in: window)
            body["region"] = region
            body["surface_focus"] = MainActor.assumeIsolated {
                (window.windowController as? WorkspaceController)?.workspace.spaceLayout.focused.rawValue
            } ?? NSNull()
            body["space_name"] = MainActor.assumeIsolated {
                (window.windowController as? WorkspaceController)?.workspace.activeSpace.name
            } ?? NSNull()
            reply(body)
        }
    }

    /// `dy` lines; positive scrolls back (up), as a wheel turned away does.
    static func scroll(_ args: [String: Any], _ reply: Reply) throws {
        let (window, x, y) = try DebugCommands.target(args)
        let point = try DebugCommands.windowPoint(x, y, in: window)
        let lines = Int32((args["dy"] as? NSNumber)?.intValue ?? 3)
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                               wheel1: lines, wheel2: 0, wheel3: 0) else { throw Failure("no scroll event") }
        let screen = window.convertPoint(toScreen: point)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        cg.location = CGPoint(x: screen.x, y: primaryHeight - screen.y)
        guard let event = NSEvent(cgEvent: cg), let view = hitView(point, in: window) else {
            throw Failure("nothing to scroll at \(x), \(y)")
        }
        hover(point, in: window, mods: [])
        view.scrollWheel(with: event)
        reply(mouseReply(point, in: window))
    }
}
