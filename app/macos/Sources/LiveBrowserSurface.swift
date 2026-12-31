import AppKit
import SwiftUI

/// The page itself: draws Chrome's frames and sends it the mouse and keyboard.
///
/// One point here is one CSS pixel there, since the page is kept at this view's size.
final class LiveBrowserSurface: NSView, LiveSurface, NSPopoverDelegate {
    weak var browser: LiveBrowser?
    private let picture = CALayer()
    /// The agent's cursor and what it is using, over the page.
    let agent = LiveAgentOverlay()
    private var wantsKeyboard = false
    private var shortcuts: Any?
    /// The ones watching for shortcuts, for the debug socket's keys.
    static let onScreen = NSHashTable<LiveBrowserSurface>.weakObjects()
    private var pressed: Set<Int> = []
    private var controlClicking = false
    private var marked = NSRange(location: NSNotFound, length: 0)
    private var datePopover: NSPopover?
    private var datePicked: (() -> Void)?
    private var colorPicked: ((String) -> Void)?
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
        layer?.addSublayer(agent)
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
        agent.frame = bounds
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

    /// What a browser does with these keys, while the page or its address has the keyboard.
    func pageShortcut(_ event: NSEvent) -> Bool {
        guard let browser, browser.status != .closed, let window, event.window === window,
              window.firstResponder === self || ((browser.editingAddress || browser.editingFind) && window.fieldEditorInUse != nil)
        else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let shortcut = LiveBrowserShortcut(key: event.charactersIgnoringModifiers ?? "", flags: flags)
        switch shortcut {
        case .address: browser.focusAddress()
        case .newTab: browser.newTab()
        case .closeTab: if let id = browser.shownID { browser.closeTab(id) }
        case .back: browser.go(-1)
        case .forward: browser.go(1)
        case .reload: browser.reload()
        case .nextTab: browser.showNextTab(1)
        case .previousTab: browser.showNextTab(-1)
        case .find: browser.startFinding()
        case .findNext, .findPrevious:
            guard browser.finding else { return false }
            browser.find(backwards: shortcut == .findPrevious)
        case nil: return false
        }
        return true
    }

    private func fit() {
        if window != nil { browser?.resize(to: bounds.size) }
    }

    /// Shows a page's dropdown as a menu until it closes. `choose` gets the chosen option's index.
    func show(_ dropdown: LiveBrowserDropdown, at point: CGPoint, choose: @escaping (Int) -> Void) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for option in dropdown.options {
            guard let index = option.index else {
                menu.addItem(.sectionHeader(title: option.label))
                continue
            }
            let item = BlockMenuItem(option.label) { choose(index) }
            item.isEnabled = option.enabled
            item.state = index == dropdown.selected ? .on : .off
            menu.addItem(item)
        }
        present(menu, on: menu.items.first { $0.state == .on }, at: point)
    }

    func show(_ items: [NSMenuItem], at point: CGPoint) {
        let menu = NSMenu()
        items.forEach(menu.addItem)
        present(menu, on: nil, at: point)
    }

    private func present(_ menu: NSMenu, on item: NSMenuItem?, at point: CGPoint) {
        menuForTesting = menu
        // A background test build has no real pointer to track the menu with.
        guard ProcessInfo.processInfo.environment["GHOSTTY_DEBUG_SOCKET"] == nil || window?.isKeyWindow == true else { return }
        menu.popUp(positioning: item, at: point, in: self)
        menuForTesting = nil
        // The menu took the button's release with it.
        pressed.removeAll()
    }

    // MARK: Pickers

    func pickDate(_ date: LiveBrowserDate, at point: CGPoint, _ set: @escaping (String) -> Void, done: @escaping () -> Void) {
        closePickers()
        guard window != nil else { return done() }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: LiveBrowserDateView(date: date, set: set) { [weak popover] in popover?.close() })
        datePicked = done
        popover.delegate = self
        datePopover = popover
        popover.show(relativeTo: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8), of: self, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === datePopover else { return }
        datePopover = nil
        datePicked?()
        datePicked = nil
    }

    /// In macOS's own panel, which stays open to try colors with.
    func pickColor(_ color: NSColor, _ set: @escaping (String) -> Void) {
        colorPicked = nil  // The last field's, or it would get this one's color.
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.isRestorable = false  // Or macOS opens it again with the app, for nothing.
        panel.color = color
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged))
        colorPicked = set
        panel.orderFront(nil)
    }

    @objc private func colorChanged(_ panel: NSColorPanel) { colorPicked?(panel.color.inputHex) }

    /// Their page is going, or going out of sight.
    func closePickers() {
        datePopover?.close()
        guard colorPicked != nil else { return }
        colorPicked = nil
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.close()
    }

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

    /// Control-click is a right-click, until the button is let go.
    private func button(_ event: NSEvent) -> Int {
        switch event.type {
        case .leftMouseDown:
            controlClicking = event.modifierFlags.contains(.control)
            return controlClicking ? 1 : 0
        case .leftMouseUp, .leftMouseDragged: return controlClicking ? 1 : 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: return 1
        default: return event.buttonNumber
        }
    }

    private func press(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        if browser?.picking == true {
            browser?.pick(at: convert(event.locationInWindow, from: nil))
            return
        }
        let button = button(event)
        pressed.insert(button)
        send("mousePressed", event, button: button)
    }

    private func release(_ event: NSEvent) {
        let button = button(event)
        guard pressed.remove(button) != nil else { return }
        send("mouseReleased", event, button: button)
    }

    private func drag(_ event: NSEvent) {
        let button = button(event)
        guard pressed.contains(button) else { return }
        send("mouseMoved", event, button: button)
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
        if let dialog = browser?.dialog {
            // Not a key still held from whatever opened it.
            guard !event.isARepeat else { return }
            if event.keyCode == 53 { browser?.answerDialog(dialog.kind == "alert") }
            if [36, 76].contains(event.keyCode) {
                browser?.answerDialog(true, text: dialog.kind == "prompt" ? dialog.suggestion : nil)
            }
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
        case ([.command], "c"): browser?.copy()
        case ([.command], "x"): browser?.copy(cut: true)
        case ([.command], "v"): browser?.paste()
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
    case address, newTab, closeTab, back, forward, reload, nextTab, previousTab, find, findNext, findPrevious

    init?(key: String, flags: NSEvent.ModifierFlags) {
        switch (flags, key.lowercased()) {
        case ([.command], "l"): self = .address
        case ([.command], "t"): self = .newTab
        case ([.command], "w"): self = .closeTab
        case ([.command], "["): self = .back
        case ([.command], "]"): self = .forward
        case ([.command], "r"): self = .reload
        case ([.command], "f"): self = .find
        case ([.command], "g"): self = .findNext
        case ([.command, .shift], "g"): self = .findPrevious
        case ([.command, .shift], "]"), ([.command, .shift], "}"), ([.control], "\t"): self = .nextTab
        case ([.command, .shift], "["), ([.command, .shift], "{"), ([.control, .shift], "\u{19}"), ([.control, .shift], "\t"):
            self = .previousTab
        default: return nil
        }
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
