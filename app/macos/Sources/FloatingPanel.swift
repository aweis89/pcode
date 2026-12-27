import AppKit

/// A borderless child window for one card. It takes the keyboard (search and path
/// fields, toggles) and hands key equivalents it doesn't use to its parent, so the
/// window's shortcuts keep working while it is open.
final class FloatingPanel: NSPanel {
    weak var controller: FloatingCardController?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        worksWhenModal = true
        animationBehavior = .none
        isMovable = false
        isMovableByWindowBackground = false
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        setAccessibilitySubrole(.floatingWindow)
    }

    override var canBecomeKey: Bool { controller?.options.hover != true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.keyCode == 53,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           !handlesEscapeLocally
        {
            // Close after this event finishes routing so the parent window doesn't become
            // key mid-dispatch and receive the same Escape.
            DispatchQueue.main.async { [weak self] in
                self?.controller?.close(animated: true, notify: true)
            }
            return
        }
        if event.type == .keyDown, controller?.options.staysWhileWorking == true, event.isTyping, let parent {
            controller?.close(animated: true, notify: true)
            parent.sendEvent(event)
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // Plain Escape closes this card (unless a picker's search field or IME takes it first),
        // never a drawer or sheet underneath.
        if event.keyCode == 53, mods.isEmpty {
            if handlesEscapeLocally { return false }
            DispatchQueue.main.async { [weak self] in
                self?.controller?.close(animated: true, notify: true)
            }
            return true
        }
        if super.performKeyEquivalent(with: event) { return true }
        // Only forward shortcut chords to the parent; plain keys stay in the card.
        guard !mods.intersection([.command, .option, .control]).isEmpty else { return false }
        return parent?.performKeyEquivalent(with: event) ?? false
    }

    /// Whether the panel's focused control should process Escape itself before closing.
    private var handlesEscapeLocally: Bool {
        if let editor = firstResponder as? NSTextView, (editor.delegate as AnyObject?) is PickField {
            return true
        }
        if let input = firstResponder as? NSTextInputClient, input.hasMarkedText() {
            return true
        }
        return false
    }

    /// File > Close (`⌘W`) sends `close:`: close the card, never the session underneath.
    @IBAction func close(_ sender: Any?) {
        controller?.close(animated: true, notify: true)
    }

    override func performClose(_ sender: Any?) {
        controller?.close(animated: true, notify: true)
    }

    override func cancelOperation(_ sender: Any?) {
        controller?.close(animated: true, notify: true)
    }
}

private extension NSEvent {
    /// A key that writes something, rather than one that moves, picks or runs a shortcut.
    var isTyping: Bool {
        guard modifierFlags.isDisjoint(with: [.command, .control]),
              let scalar = characters?.unicodeScalars.first else { return false }
        // AppKit's arrows and function keys are in this private range.
        return scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
    }
}
