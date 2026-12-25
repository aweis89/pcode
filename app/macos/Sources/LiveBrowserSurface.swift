import AppKit

/// The page itself: draws Chrome's frames and sends it the mouse and keyboard.
///
/// One point here is one CSS pixel there, since the page is kept at this view's size.
final class LiveBrowserSurface: NSView, LiveSurface {
    weak var browser: LiveBrowser?
    private let picture = CALayer()
    private let pointer = LiveBrowserPointer()
    private var wantsKeyboard = false
    private var shortcuts: Any?
    /// The ones watching for shortcuts, for the debug socket's keys.
    static let onScreen = NSHashTable<LiveBrowserSurface>.weakObjects()
    private var pressed: Set<Int> = []
    private var marked = NSRange(location: NSNotFound, length: 0)
    private var choice: Int?
    private(set) var menuForTesting: NSMenu?
    private var cursorAsked = Date.distantPast
    private var cursor = NSCursor.arrow
    /// What `interpretKeyEvents` made of the key being handled.
    private var typed: String?
    private var interpreting = false
    private var commands: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.white.cgColor
        // Never stretched: while resizing, the last frame stays put until the next one fits.
        // The top, that is: AppKit flips this view's layers, and gravity with them.
        picture.contentsGravity = .bottomLeft
        picture.contentsScale = LiveBrowser.frameScale
        picture.anchorPoint = .zero
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(picture)
        layer?.addSublayer(pointer)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Live browser page")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        picture.frame = bounds
        fit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        browser?.setVisible(window != nil)
        fit()
        if window == nil {
            shortcuts.map(NSEvent.removeMonitor)
            shortcuts = nil
            wantsKeyboard = false
            Self.onScreen.remove(self)
        } else if shortcuts == nil {
            if wantsKeyboard { DispatchQueue.main.async { [weak self] in self?.takeKeyboard() } }
            Self.onScreen.add(self)
            // Ahead of the app's own: ⌘L is the model picker and ⌘W closes the window.
            shortcuts = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated { self?.pageShortcut(event) == true } ? nil : event
            }
        }
    }

    /// Now, or once it is on screen.
    func takeKeyboard() {
        wantsKeyboard = window?.makeFirstResponder(self) != true
    }

    func showPointer(at point: CGPoint, pressed: Bool) { pointer.move(to: point, pressed: pressed) }
    func hidePointer() { pointer.hide() }

    /// What a browser does with these keys, while the page or its address has the keyboard.
    func pageShortcut(_ event: NSEvent) -> Bool {
        guard let browser, browser.status != .closed, let window, event.window === window,
              window.firstResponder === self || (browser.editingAddress && window.fieldEditorInUse != nil)
        else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch LiveBrowserShortcut(key: event.charactersIgnoringModifiers ?? "", flags: flags) {
        case .address: browser.focusAddress()
        case .newTab: browser.newTab()
        case .closeTab: if let id = browser.shownID { browser.closeTab(id) }
        case .back: browser.go(-1)
        case .forward: browser.go(1)
        case .reload: browser.reload()
        case .nextTab: browser.showNextTab(1)
        case .previousTab: browser.showNextTab(-1)
        case nil: return false
        }
        return true
    }

    private func fit() {
        if window != nil { browser?.resize(to: bounds.size) }
    }

    /// Shows a page's dropdown as a menu until it closes. The chosen option's index, if any.
    func choose(from dropdown: LiveBrowserDropdown, at point: CGPoint) -> Int? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for option in dropdown.options {
            let item: NSMenuItem = option.index == nil ? .sectionHeader(title: option.label)
                : NSMenuItem(title: option.label, action: #selector(chooseOption), keyEquivalent: "")
            item.target = self
            item.tag = option.index ?? -1
            item.isEnabled = option.enabled
            item.state = option.index == dropdown.selected ? .on : .off
            menu.addItem(item)
        }
        choice = nil
        menuForTesting = menu
        // A background test build has no real pointer to track the menu with.
        guard ProcessInfo.processInfo.environment["GHOSTTY_DEBUG_SOCKET"] == nil || window?.isKeyWindow == true else { return nil }
        menu.popUp(positioning: menu.items.first { $0.state == .on }, at: point, in: self)
        // The menu took the button's release with it.
        pressed.removeAll()
        return choice
    }

    @objc private func chooseOption(_ item: NSMenuItem) { choice = item.tag }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self))
    }

    private func send(_ type: String, _ event: NSEvent, button: Int? = nil) {
        let names = ["left", "right", "middle", "back", "forward"]
        browser?.mouse(
            type, at: convert(event.locationInWindow, from: nil),
            button: button.flatMap { names.indices.contains($0) ? names[$0] : nil } ?? "none",
            buttons: pressed.reduce(0) { $0 | 1 << $1 },
            clicks: type == "mouseMoved" ? 0 : event.clickCount,
            modifiers: LiveBrowserKeys.modifiers(event.modifierFlags))
    }

    private func press(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        if browser?.picking == true {
            browser?.pick(at: convert(event.locationInWindow, from: nil))
            return
        }
        pressed.insert(event.buttonNumber)
        send("mousePressed", event, button: event.buttonNumber)
    }

    private func release(_ event: NSEvent) {
        guard pressed.remove(event.buttonNumber) != nil else { return }
        send("mouseReleased", event, button: event.buttonNumber)
    }

    private func drag(_ event: NSEvent) {
        guard pressed.contains(event.buttonNumber) else { return }
        send("mouseMoved", event, button: event.buttonNumber)
    }

    override func mouseDown(with event: NSEvent) { press(event) }
    override func mouseUp(with event: NSEvent) { release(event) }
    override func mouseDragged(with event: NSEvent) { drag(event) }
    override func rightMouseDown(with event: NSEvent) { press(event) }
    override func rightMouseUp(with event: NSEvent) { release(event) }
    override func rightMouseDragged(with event: NSEvent) { drag(event) }
    override func otherMouseDown(with event: NSEvent) { press(event) }
    override func otherMouseUp(with event: NSEvent) { release(event) }
    override func otherMouseDragged(with event: NSEvent) { drag(event) }

    override func mouseMoved(with event: NSEvent) {
        send("mouseMoved", event)
        refreshCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }
    override func cursorUpdate(with event: NSEvent) { cursor.set() }

    private func refreshCursor(at point: CGPoint) {
        if browser?.picking == true { return NSCursor.crosshair.set() }
        guard Date().timeIntervalSince(cursorAsked) > 0.04 else { return }
        cursorAsked = Date()
        browser?.cursor(at: point) { [weak self] name in
            guard let self else { return }
            cursor = LiveBrowserKeys.cursor(name)
            guard let window, bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
            cursor.set()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 40
        let delta = CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit)
        guard delta != .zero else { return }
        browser?.scroll(
            at: convert(event.locationInWindow, from: nil), by: delta,
            modifiers: LiveBrowserKeys.modifiers(event.modifierFlags))
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        if browser?.dialog != nil {
            // Not a key still held from whatever opened it.
            guard !event.isARepeat else { return }
            if event.keyCode == 53 { browser?.answerDialog(false) }
            if [36, 76].contains(event.keyCode) { browser?.answerDialog(true) }
            return
        }
        typed = nil
        commands = []
        let composing = hasMarkedText()
        interpreting = true
        interpretKeyEvents([event])
        interpreting = false
        // The input method took it: it is composing, or just finished and inserted the text.
        if composing || hasMarkedText() { return }
        browser?.key(LiveBrowserKeys.down(event, typed: typed, commands: commands))
        typed = nil
    }

    override func keyUp(with event: NSEvent) {
        guard !hasMarkedText() else { return }
        browser?.key(LiveBrowserKeys.up(event))
    }

    /// Pages see modifiers too: shift-click and shortcuts read them from the keys themselves.
    override func flagsChanged(with event: NSEvent) {
        guard browser?.userDriving == true, let flag = LiveBrowserKeys.modifierKeys[event.keyCode] else { return }
        browser?.key(event.modifierFlags.contains(flag)
            ? LiveBrowserKeys.down(event, typed: nil, commands: []) : LiveBrowserKeys.up(event))
    }

    /// Editing shortcuts go to the page; every other ⌘ key stays Pcode's.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        guard window?.firstResponder === self else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (flags, key) {
        case ([.command], "c"): browser?.copySelection(cut: false)
        case ([.command], "x"): browser?.copySelection(cut: true)
        case ([.command], "v"):
            if let text = NSPasteboard.general.string(forType: .string) { browser?.insertText(text) }
        case ([.command], "a"): browser?.key(LiveBrowserKeys.down(event, typed: nil, commands: ["selectAll"]))
        case ([.command], "z"): browser?.key(LiveBrowserKeys.down(event, typed: nil, commands: ["undo"]))
        case ([.command, .shift], "z"): browser?.key(LiveBrowserKeys.down(event, typed: nil, commands: ["redo"]))
        default:
            // ⌘← and the like move the caret, as in any text field.
            guard flags.contains(.command), [123, 124, 125, 126, 51].contains(event.keyCode) else { return false }
            keyDown(with: event)
        }
        return true
    }
}

extension LiveBrowserSurface: @preconcurrency NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        let wasComposing = hasMarkedText()
        marked = NSRange(location: NSNotFound, length: 0)
        if wasComposing || !interpreting {
            browser?.insertText(text)  // From an input method, dictation or the emoji picker.
        } else {
            typed = (typed ?? "") + text
        }
    }

    override func doCommand(by selector: Selector) {
        // `moveWordLeft:` is Chrome's `moveWordLeft`. The insert… family is just the key.
        let name = String(NSStringFromSelector(selector).dropLast())
        if !name.hasPrefix("insert"), name != "noop", name != "cancelOperation" { commands.append(name) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        marked = text.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: text.utf16.count)
        browser?.compose(text, selection: selectedRange)
    }

    func unmarkText() { marked = NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { marked.location != NSNotFound }
    func markedRange() -> NSRange { marked }
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Where input method candidates open. The page's caret isn't known here, so the pointer.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        NSRect(origin: NSEvent.mouseLocation, size: CGSize(width: 1, height: 18))
    }
}

extension NSWindow {
    /// The editor of the text field that has the keyboard.
    var fieldEditorInUse: NSTextView? { (firstResponder as? NSTextView).flatMap { $0.isFieldEditor ? $0 : nil } }
}

/// The browser keys the live page answers itself.
enum LiveBrowserShortcut: Equatable {
    case address, newTab, closeTab, back, forward, reload, nextTab, previousTab

    init?(key: String, flags: NSEvent.ModifierFlags) {
        switch (flags, key.lowercased()) {
        case ([.command], "l"): self = .address
        case ([.command], "t"): self = .newTab
        case ([.command], "w"): self = .closeTab
        case ([.command], "["): self = .back
        case ([.command], "]"): self = .forward
        case ([.command], "r"): self = .reload
        case ([.command, .shift], "]"), ([.command, .shift], "}"), ([.control], "\t"): self = .nextTab
        case ([.command, .shift], "["), ([.command, .shift], "{"), ([.control, .shift], "\u{19}"), ([.control, .shift], "\t"):
            self = .previousTab
        default: return nil
        }
    }
}

/// Where the agent's mouse is, gliding between its clicks so they can be followed.
final class LiveBrowserPointer: CALayer {
    private let arrow = CAShapeLayer()
    private var hiding: DispatchWorkItem?

    override init() {
        super.init()
        let path = CGMutablePath()  // Tip at the origin, y down as in the page.
        path.addLines(between: [
            .zero, CGPoint(x: 0, y: 17), CGPoint(x: 4.5, y: 13), CGPoint(x: 11.5, y: 12.5),
        ])
        path.closeSubpath()
        arrow.path = path
        arrow.fillColor = NSColor.controlAccentColor.cgColor
        arrow.strokeColor = NSColor.white.cgColor
        arrow.lineWidth = 1.5
        arrow.lineJoin = .round
        arrow.shadowOpacity = 0.35
        arrow.shadowRadius = 2
        arrow.shadowOffset = CGSize(width: 0, height: 1)
        addSublayer(arrow)
        opacity = 0
        zPosition = 1
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("not used") }

    func move(to point: CGPoint, pressed: Bool) {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        // Appears in place, then glides.
        CATransaction.setAnimationDuration(opacity == 0 || still ? 0 : 0.18)
        position = point
        CATransaction.commit()
        opacity = 1
        if pressed, !still { ripple() }
        hiding?.cancel()
        let hide = DispatchWorkItem { [weak self] in self?.hide() }
        hiding = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: hide)
    }

    func hide() {
        hiding?.cancel()
        opacity = 0
    }

    private func ripple() {
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -14, y: -14, width: 28, height: 28), transform: nil)
        ring.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor
        ring.strokeColor = NSColor.controlAccentColor.cgColor
        ring.lineWidth = 1.5
        ring.opacity = 0
        insertSublayer(ring, below: arrow)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.2
        grow.toValue = 1.3
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let both = CAAnimationGroup()
        both.animations = [grow, fade]
        both.duration = 0.45
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(both, forKey: "ripple")
        CATransaction.commit()
    }
}

/// AppKit keys in the terms of Chrome's `Input.dispatchKeyEvent`.
enum LiveBrowserKeys {
    static let modifierKeys: [UInt16: NSEvent.ModifierFlags] = [
        54: .command, 55: .command, 56: .shift, 60: .shift, 58: .option, 61: .option, 59: .control, 62: .control,
    ]

    /// Key code to (DOM `code`, DOM `key` when it isn't the character, Windows key code).
    private static let named: [UInt16: (code: String, key: String?, windows: Int)] = [
        36: ("Enter", "Enter", 13), 76: ("NumpadEnter", "Enter", 13), 48: ("Tab", "Tab", 9), 49: ("Space", " ", 32),
        51: ("Backspace", "Backspace", 8), 117: ("Delete", "Delete", 46), 53: ("Escape", "Escape", 27),
        123: ("ArrowLeft", "ArrowLeft", 37), 126: ("ArrowUp", "ArrowUp", 38), 124: ("ArrowRight", "ArrowRight", 39),
        125: ("ArrowDown", "ArrowDown", 40), 115: ("Home", "Home", 36), 119: ("End", "End", 35),
        116: ("PageUp", "PageUp", 33), 121: ("PageDown", "PageDown", 34),
        55: ("MetaLeft", "Meta", 91), 54: ("MetaRight", "Meta", 93), 56: ("ShiftLeft", "Shift", 16),
        60: ("ShiftRight", "Shift", 16), 58: ("AltLeft", "Alt", 18), 61: ("AltRight", "Alt", 18),
        59: ("ControlLeft", "Control", 17), 62: ("ControlRight", "Control", 17),
        27: ("Minus", nil, 189), 24: ("Equal", nil, 187), 33: ("BracketLeft", nil, 219), 30: ("BracketRight", nil, 221),
        42: ("Backslash", nil, 220), 41: ("Semicolon", nil, 186), 39: ("Quote", nil, 222), 43: ("Comma", nil, 188),
        47: ("Period", nil, 190), 44: ("Slash", nil, 191), 50: ("Backquote", nil, 192),
    ]
    private static let letters: [UInt16: Character] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
    ]
    private static let digits: [UInt16: Character] = [
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
    ]

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.option) ? 1 : 0) | (flags.contains(.control) ? 2 : 0)
            | (flags.contains(.command) ? 4 : 0) | (flags.contains(.shift) ? 8 : 0)
    }

    private static func identity(_ event: NSEvent) -> [String: Any] {
        let keyCode = event.keyCode
        var params: [String: Any] = ["nativeVirtualKeyCode": Int(keyCode), "modifiers": modifiers(event.modifierFlags)]
        if let key = named[keyCode] {
            params["code"] = key.code
            params["key"] = key.key
            params["windowsVirtualKeyCode"] = key.windows
        } else if let letter = letters[keyCode] {
            params["code"] = "Key\(letter)"
            params["windowsVirtualKeyCode"] = Int(letter.asciiValue ?? 0)
        } else if let digit = digits[keyCode] {
            params["code"] = "Digit\(digit)"
            params["windowsVirtualKeyCode"] = Int(digit.asciiValue ?? 0)
        }
        if params["key"] == nil, event.type != .flagsChanged { params["key"] = event.characters ?? "" }
        return params
    }

    static func down(_ event: NSEvent, typed: String?, commands: [String]) -> [String: Any] {
        var params = identity(event)
        var text = typed
        if text == nil, event.keyCode == 36 || event.keyCode == 76, !event.modifierFlags.contains(.command) { text = "\r" }
        // Only a key that types is a `keyDown`; Chrome makes the keypress from its text.
        params["type"] = text == nil ? "rawKeyDown" : "keyDown"
        if let text {
            params["text"] = text
            if named[event.keyCode]?.key == nil { params["key"] = text }
        }
        if !commands.isEmpty { params["commands"] = commands }
        if event.type == .keyDown, event.isARepeat { params["autoRepeat"] = true }
        return params
    }

    static func up(_ event: NSEvent) -> [String: Any] {
        var params = identity(event)
        params["type"] = "keyUp"
        return params
    }

    static func cursor(_ name: String) -> NSCursor {
        switch name {
        case "pointer": .pointingHand
        case "text": .iBeam
        case "vertical-text": .iBeamCursorForVerticalLayout
        case "crosshair": .crosshair
        case "grab", "move", "all-scroll": .openHand
        case "grabbing": .closedHand
        case "not-allowed", "no-drop": .operationNotAllowed
        case "col-resize", "ew-resize", "e-resize", "w-resize": .resizeLeftRight
        case "row-resize", "ns-resize", "n-resize", "s-resize": .resizeUpDown
        case "context-menu": .contextualMenu
        case "copy": .dragCopy
        case "alias": .dragLink
        default: .arrow
        }
    }
}
