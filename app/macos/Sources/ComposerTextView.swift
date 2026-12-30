import AppKit
import Combine
import SwiftUI

/// The native composer's text view: plain text on TextKit 2, with the terminal editor's
/// keys (`pcode.prompt_keys`) for sending; everything else is `NSTextView`'s own
/// macOS and Emacs-style editing.
///
/// | Key | Does |
/// | --- | --- |
/// | Enter | send (`!cmd` runs in the shell, `/cmd` is a command) |
/// | Shift+Enter, Option+Enter, Ctrl+J | newline |
/// | Ctrl+Enter | interrupt the turn and send |
/// | Ctrl+C | clear the draft; with nothing typed, interrupt a busy session |
/// | Ctrl+S | cycle the send mode for the next send (steering, queue, interrupt) |
/// | Tab | open completion (with the menu open: take the selected or first row) |
/// | Cmd+Shift+A | insert a file reference from a picker |
/// | Cmd+Shift+K | show the plan's checklist |
/// | Ctrl+Q | open or close the /btw side chat |
/// | Ctrl+\ | next /btw thread (Escape closes the side chat) |
///
/// With `editing_mode vi`, `ViEngine` takes keys first: normal, visual and insert
/// modes, `vi_escape_sequence`, and the `vi_key_prefix` leader for `bindings.json` shortcuts.
///
/// Ctrl+D is left to `NSTextView` (delete forward): the terminal's "exit on an empty
/// prompt" has no place in a pane you close with ⌘W, and its busy-cancel is Ctrl+C's.
///
/// Hooks for later phases are the `on…` closures below: each returns whether it handled
/// the event, and the default (nil) leaves it to `NSTextView`.
final class ComposerTextView: NSTextView {
    enum Action: Equatable {
        case submit
        case interruptSubmit
        /// Cmd+Return in the running grid: the draft goes to every running session.
        case submitToEveryone
        case newline
        case clearOrCancel
        case cycleSendMode
        /// Up on the first line or Down on the last: history recall.
        case historyPrevious
        case historyNext
        /// While the completion menu is open.
        case menuPrevious
        case menuNext
        case menuAccept
        case menuClose
        /// Cmd+Shift+A: browse the workspace for a file to name.
        case openFilePicker
        /// Tab with the menu closed: open completion, never type a tab.
        case complete
        /// Cmd+Shift+K: show or hide the plan's checklist.
        case showPlan
        /// Escape with the menu closed: close the /btw side chat, else `NSTextView`'s.
        case escape
        /// Ctrl+\: the next /btw thread, while the side chat shows one.
        case nextThread
        /// Ctrl+Q: open or close the /btw side chat.
        case toggleBtw
    }

    var onAction: ((Action) -> Bool)?
    /// Dictation sees every key first (`Dictation.handleKey`); true when it took it.
    var onDictationKey: ((_ event: NSEvent, _ keyEquivalent: Bool) -> Bool)?
    /// What the dictation hold key dictates into when this view has the keyboard: the
    /// composer or side chat that owns this editor. Nil where dictation isn't offered.
    weak var dictationTarget: (any DictationTarget)?
    /// ⌘W, for an editor in a card of its own (the /btw side chat) that closes before the pane.
    var onClose: (() -> Void)?
    /// Whether the completion menu is open (it takes Tab, arrows, Escape, Ctrl+L/N/P).
    var isMenuOpen: () -> Bool = { false }
    /// Paste or drop of an image or files (`PastedImage`). True when taken.
    var onPasteImage: ((NSPasteboard) -> Bool)?
    /// Every edit, with the caret: where `@` and `/` completion (phase 3) will listen.
    var onTextChange: ((_ text: String, _ caret: NSRange) -> Void)?
    var placeholder = "" {
        didSet {
            setAccessibilityPlaceholderValue(placeholder)
            needsDisplay = true
        }
    }
    var placeholderColor = NSColor.placeholderTextColor { didSet { needsDisplay = true } }
    /// Moved into a window: the session may have asked for focus before it was mounted.
    var onWindowChange: (() -> Void)?
    /// AppKit can also propose this view directly during key-view traversal.
    var isInputCovered: () -> Bool = { false }
    /// First-responder transitions so the composer card can subtly accent its border.
    var onFocusChange: ((Bool) -> Void)?
    /// What `event` does in the composer, or nil for `NSTextView`'s own handling.
    static func action(
        keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
        onFirstLine: Bool, onLastLine: Bool, menuOpen: Bool = false,
        shortcutKey: String? = nil, shortcuts: ShortcutStore = .shared
    ) -> Action? {
        let mods = modifiers.intersection([.shift, .control, .option, .command])
        if menuOpen {
            switch (keyCode, mods) {
            case (48, []): return .menuAccept        // Tab
            case (126, []): return .menuPrevious     // Up
            case (125, []): return .menuNext         // Down
            case (53, []): return .menuClose         // Escape
            default: break
            }
            if mods == .control {
                switch characters?.lowercased() {
                case "l": return .menuAccept
                case "p": return .menuPrevious
                case "n": return .menuNext
                default: break
                }
            }
        }
        // `characters` keeps Shift (`{` for ⇧[); shortcuts are saved unshifted.
        let key = shortcutKey ?? characters
        if shortcuts.matches(.insertFile, characters: key, modifiers: mods) { return .openFilePicker }
        if shortcuts.matches(.togglePlan, characters: key, modifiers: mods) { return .showPlan }
        if keyCode == 48, mods.isEmpty { return .complete }
        if keyCode == 53, mods.isEmpty { return .escape }
        let isReturn = keyCode == 36 || keyCode == 76
        if isReturn {
            switch mods {
            case []: return .submit
            case .control: return .interruptSubmit
            case .command: return .submitToEveryone
            case .shift, .option: return .newline
            default: return nil
            }
        }
        if mods == .control {
            switch characters?.lowercased() {
            case "j": return .newline
            case "c": return .clearOrCancel
            case "s": return .cycleSendMode
            case "q": return .toggleBtw
            case "\\": return .nextThread
            default: return nil
            }
        }
        if mods.isEmpty {
            if keyCode == 126, onFirstLine { return .historyPrevious }
            if keyCode == 125, onLastLine { return .historyNext }
        }
        return nil
    }

    // MARK: Vi mode

    /// Vi editing (`editing_mode vi`), or nil for the macOS and Emacs-style keys.
    private(set) var vi: ViEngine?
    /// The key pressed after the vi leader (`vi_key_prefix`).
    var onViLeader: ((String) -> Void)?
    /// The vi leader was pressed: show what can follow it.
    var onViLeaderPending: (() -> Void)?
    /// A pending vi leader sequence was cancelled without running a shortcut.
    var onViLeaderCancel: (() -> Void)?
    private var viCaretColor = NSColor.textColor

    func configureVi(_ settings: ViSettings) {
        if !viObserving {
            viObserving = true
            // Settings › Advanced applies to composers already open.
            NotificationCenter.default.addObserver(
                self, selector: #selector(viSettingsChanged), name: ViSettings.didChange, object: nil)
            // The block caret, like the bar, shows only in the key window.
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(viWindowKeyChanged(_:)), name: name, object: nil)
            }
        }
        // Unchanged settings keep the engine, and with it the mode and register.
        guard vi?.settings != (settings.enabled ? settings : nil) else { return }
        let hadVi = vi != nil
        vi = settings.enabled ? ViEngine(settings: settings) : nil
        vi?.onModeChange = { [weak self] mode in
            guard let self else { return }
            // Each stay in insert mode is its own undo step, as vim's.
            self.breakUndoCoalescing()
            self.viModeChanged()
            self.onViModeChange?(mode)
        }
        vi?.onLeaderCancel = { [weak self] in
            self?.onViLeaderCancel?()
        }
        // Without vi before or after, nothing about the caret changes.
        guard hadVi || vi != nil else { return }
        viModeChanged()
        onViModeChange?(vi?.mode ?? .insert)
    }

    private var viObserving = false

    @objc private func viSettingsChanged() {
        configureVi(.load())
    }

    /// Vi left or entered insert mode: the completion menu belongs to insert mode.
    var onViModeChange: ((ViEngine.Mode) -> Void)?

    /// Whether keys type text: always without vi, else only in insert mode.
    var viInserting: Bool { vi.map { $0.mode == .insert } ?? true }

    @objc private func viWindowKeyChanged(_ note: Notification) {
        if vi != nil, note.object as? NSWindow === window { needsDisplay = true }
    }

    /// A fresh prompt starts in insert mode, as the terminal's does after a send.
    func resetViMode() {
        vi?.reset()
    }

    /// Cancel any pending vi leader, operator, motion, or count state without discarding the draft.
    @discardableResult
    func cancelPendingVi() -> Bool {
        guard let vi, vi.cancelPending() else { return false }
        needsDisplay = true
        return true
    }

    private var viShowsBlock: Bool { !hidesCaret && (vi.map { $0.mode != .insert } ?? false) }

    /// The caret's colour, whether or not it is showing.
    var caretColor: NSColor { viCaretColor }

    /// Dictation draws a caret of its own (`DictationCaret`).
    var hidesCaret = false { didSet { viModeChanged() } }

    /// Normal mode hides the bar caret for a block drawn over the character (`draw(_:)`).
    private func viModeChanged() {
        super.insertionPointColor = hidesCaret || viShowsBlock ? .clear : viCaretColor
        needsDisplay = true
    }

    override var insertionPointColor: NSColor? {
        get { super.insertionPointColor }
        set {
            viCaretColor = newValue ?? .textColor
            super.insertionPointColor = hidesCaret || viShowsBlock ? .clear : newValue
        }
    }

    /// True when vi took the key.
    private func handleVi(_ event: NSEvent) -> Bool {
        guard let vi, !hasMarkedText() else { return false }
        // The completion menu keeps its keys (Tab, arrows, Escape, Ctrl+N/P/L).
        if isMenuOpen(),
           let action = Self.action(
               keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags, onFirstLine: false, onLastLine: false, menuOpen: true),
           [.menuAccept, .menuPrevious, .menuNext, .menuClose].contains(action),
           // Escape in insert mode leaves it in one press; the menu closes with it.
           !(action == .menuClose && vi.mode == .insert)
        {
            return false
        }
        switch vi.handle(ViKey(event: event), in: self) {
        case .pass:
            return false
        case .handled:
            needsDisplay = true
        case .action(let action):
            _ = onAction?(action)
        case .leaderPending:
            onViLeaderPending?()
        case .leader(let key):
            onViLeader?(key)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if onDictationKey?(event, false) == true { return }
        if handleVi(event) { return }
        // An input method composing text gets every key, Return included.
        if !hasMarkedText(),
           let action = Self.action(
               keyCode: event.keyCode,
               characters: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags,
               onFirstLine: caretOnFirstLine,
               onLastLine: caretOnLastLine,
               menuOpen: isMenuOpen(),
               shortcutKey: Shortcut.key(of: event))
        {
            if action == .newline {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if onAction?(action) == true { return }
            if action == .historyPrevious || action == .historyNext || action == .escape || action == .nextThread
                || action == .submitToEveryone {
                return super.keyDown(with: event)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Ctrl+key chords (and the Insert File / plan shortcuts) arrive here first when a menu item claims them.
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let shortcuts = ShortcutStore.shared
        if window?.firstResponder === self, onDictationKey?(event, true) == true { return true }
        if let onClose, window?.firstResponder === self, !hasMarkedText(),
           mods == .command, event.charactersIgnoringModifiers?.lowercased() == "w"
        {
            onClose()
            return true
        }
        if window?.firstResponder === self, !hasMarkedText(),
           mods == .control || shortcuts.matches(.insertFile, event) || shortcuts.matches(.togglePlan, event),
           let action = Self.action(
               keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags, onFirstLine: false, onLastLine: false,
               menuOpen: isMenuOpen(), shortcutKey: Shortcut.key(of: event)),
           action != .newline
        {
            if handleVi(event) { return true }
            return onAction?(action) == true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        // Text wins whenever there is any (`PastedImage.prefersImage`).
        let board = NSPasteboard.general
        if PastedImage.prefersImage(board) || PastedImage.transientPath(in: board) != nil,
           onPasteImage?(board) == true { return }
        pasteAsPlainText(sender)
    }

    /// A plain-text view turns Paste off for an image-only pasteboard, and the menu then
    /// never calls `paste(_:)`: keep it on when the composer can name the image.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), PastedImage.prefersImage(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    /// Images and files can be dropped too (they are named by path).
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.fileURL, .png, .tiff]
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // A dropped file or image is named by path, as the terminal types a dropped file.
        let board = sender.draggingPasteboard
        if PastedImage.canPaste(board), onPasteImage?(board) == true {
            window?.makeFirstResponder(self)
            return true
        }
        return super.performDragOperation(sender)
    }

    // MARK: Pictures

    /// The pictures the draft names, each drawn as one pill over its path. Always those of the
    /// text as it is: AppKit moves the caret and lays out text before `didChangeText`.
    var images: [PromptImages.Reference] { parse().images }
    /// The lines the draft names that can be shown, drawn as pills too.
    var lines: [LineReference.Mention] { parse().lines }

    private struct Parsed {
        let images: [PromptImages.Reference]
        let lines: [LineReference.Mention]
        /// What each pill covers.
        var ranges: [NSRange] { images.map(\.range) + lines.map(\.range) }
    }

    /// Kept until the characters change, since every paragraph laid out asks.
    private var parsed: Parsed?

    private func parse() -> Parsed {
        if let parsed { return parsed }
        let found = Parsed(
            images: PromptImages.references(in: string),
            lines: LineReference.mentions(in: string).filter { canShowLines($0.reference) })
        parsed = found
        return found
    }

    /// Whether a reference has code to show, and so is drawn as a pill.
    var canShowLines: (LineReference) -> Bool = { _ in false }
    /// As last reported and drawn.
    private var shown = Parsed(images: [], lines: [])
    private var edits: NSObjectProtocol?

    /// Called once the view has its text storage.
    func trackImages() {
        edits = NotificationCenter.default.addObserver(
            forName: NSTextStorage.willProcessEditingNotification, object: textStorage, queue: nil
        ) { [weak self] note in
            guard (note.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true else { return }
            self?.parsed = nil
        }
    }

    deinit { edits.map(NotificationCenter.default.removeObserver) }

    var onImagesChange: (([PromptImages.Reference]) -> Void)?
    /// The lines the draft names, each once and in order, when they change.
    var onLinesChange: (([LineReference]) -> Void)?
    var pillAccent = NSColor.controlAccentColor {
        didSet { if pillAccent != oldValue { redrawPills(parse().ranges) } }
    }

    /// Read the draft's pictures and lines again. An edit in one line can renumber the others.
    private func updatePills() {
        let old = shown
        // A file can appear or go between edits; the pills and what is above the editor must agree.
        parsed = nil
        shown = parse()
        // The old places too: one may have stopped being a pill without being edited.
        if shown.images.map(\.file) != old.images.map(\.file)
            || shown.lines.map(\.reference) != old.lines.map(\.reference)
        {
            redrawPills(old.ranges + shown.ranges)
        }
        if shown.images != old.images { onImagesChange?(shown.images) }
        let references = Self.unique(shown.lines), before = Self.unique(old.lines)
        if references != before { onLinesChange?(references) }
    }

    private static func unique(_ lines: [LineReference.Mention]) -> [LineReference] {
        var seen: Set<LineReference> = []
        return lines.map(\.reference).filter { seen.insert($0).inserted }
    }

    private func redrawPills(_ ranges: [NSRange]) {
        guard let storage = textStorage, let content = textContentStorage else { return }
        content.performEditingTransaction {
            storage.beginEditing()
            for range in ranges where NSMaxRange(range) <= storage.length {
                storage.edited(.editedAttributes, range: range, changeInLength: 0)
            }
            storage.endEditing()
        }
    }

    private func pill(holding location: Int) -> NSRange? {
        parse().ranges.first { $0.location < location && location < NSMaxRange($0) }
    }

    /// `range` with a pill's text taken whole or not at all: it is one thing on screen.
    private func aroundPills(_ range: NSRange) -> NSRange {
        guard !parse().ranges.isEmpty else { return range }
        if range.length == 0 {
            guard let pill = pill(holding: range.location) else { return range }
            let before = selectedRange().location
            let start = pill.location, end = NSMaxRange(pill)
            let goesOn = before <= start || (before < end && range.location - start > end - range.location)
            return NSRange(location: goesOn ? end : start, length: 0)
        }
        let start = pill(holding: range.location)?.location ?? range.location
        let end = pill(holding: NSMaxRange(range)).map(NSMaxRange) ?? NSMaxRange(range)
        return NSRange(location: start, length: end - start)
    }

    /// Keep words typed against a pill apart from its path, or they would become part of it.
    /// Digits after a line reference do belong to it: that is how one is typed by hand.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        let words = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        let caret = selectedRange()
        guard replacementRange.location == NSNotFound || replacementRange == caret, caret.length == 0,
              !hasMarkedText(), let first = words.first, let last = words.last else {
            return super.insertText(string, replacementRange: replacementRange)
        }
        if !last.isWhitespace, parse().ranges.contains(where: { $0.location == caret.location }) {
            super.insertText(words + " ", replacementRange: replacementRange)
            setSelectedRange(NSRange(location: selectedRange().location - 1, length: 0))
        } else if first.isLetter || first.isNumber || first == "/",
                  images.contains(where: { NSMaxRange($0.range) == caret.location })
                    || lines.contains(where: {
                        NSMaxRange($0.range) == caret.location && (!first.isNumber || $0.isQuoted)
                    })
        {
            super.insertText(" " + words, replacementRange: replacementRange)
        } else {
            super.insertText(string, replacementRange: replacementRange)
        }
    }

    /// Delete the pill beside the caret whole. False when there is none.
    private func deletePill(before: Bool) -> Bool {
        let caret = selectedRange()
        guard caret.length == 0, let pill = parse().ranges.first(where: {
            (before ? NSMaxRange($0) : $0.location) == caret.location
        }) else { return false }
        removePill(pill)
        return true
    }

    private func removePill(_ range: NSRange) {
        guard shouldChangeText(in: range, replacementString: "") else { return }
        replaceCharacters(in: range, with: "")
        didChangeText()
    }

    /// Take every mention of `file` out of the draft, with the space after it.
    func removeImages(of file: URL) {
        removePills(images.filter { $0.file == file }.map(\.range))
    }

    func removeImage(_ image: PromptImages.Reference) {
        removePills([image.range])
    }

    func removeLines(_ reference: LineReference) {
        removePills(lines.filter { $0.reference == reference }.map(\.range))
    }

    private func removePills(_ ranges: [NSRange]) {
        breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
        for var range in ranges.reversed() {
            let end = NSMaxRange(range)
            if end < (string as NSString).length, (string as NSString).character(at: end) == 32 { range.length += 1 }
            removePill(range)
        }
        undoManager?.endUndoGrouping()
    }

    override func deleteBackward(_ sender: Any?) {
        if !deletePill(before: true) { super.deleteBackward(sender) }
    }
    override func deleteForward(_ sender: Any?) {
        if !deletePill(before: false) { super.deleteForward(sender) }
    }
    override func deleteWordBackward(_ sender: Any?) {
        if !deletePill(before: true) { super.deleteWordBackward(sender) }
    }
    override func deleteWordForward(_ sender: Any?) {
        if !deletePill(before: false) { super.deleteWordForward(sender) }
    }

    override func didChangeText() {
        super.didChangeText()
        updatePills()
        needsDisplay = true
        onTextChange?(string, selectedRange())
    }

    /// The caret moved without the text changing (a click, an arrow key).
    var onCaretMove: (() -> Void)?

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
        let ranges = ranges.map { NSValue(range: aroundPills($0.rangeValue)) }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !stillSelecting { onCaretMove?() }
        if viShowsBlock { needsDisplay = true }
    }

    /// Where the character at `location` starts, in this view's coordinates: the
    /// completion menu hangs from the start of the word it completes.
    func characterOrigin(at location: Int) -> NSPoint? {
        guard let window else { return nil }
        let length = (string as NSString).length
        let range = NSRange(location: max(0, min(location, length)), length: 0)
        let screen = firstRect(forCharacterRange: range, actualRange: nil)
        guard screen != .zero else { return nil }
        let inWindow = window.convertFromScreen(screen)
        return convert(inWindow, from: nil).origin
    }

    // SwiftUI can reparent the session's editor in one update. AppKit hands the
    // keyboard back to the window on removal, before viewDidMoveToWindow runs.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window, window.firstResponder === self {
            remountFocusWindow = ObjectIdentifier(window)
            DispatchQueue.main.async { [weak self] in self?.remountFocusWindow = nil }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Only its identity: a window being freed removes its views too, and a weak reference to
    /// it then is fatal.
    var remountFocusWindow: ObjectIdentifier?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?()
        onFocusChange?(window?.firstResponder === self)
    }

    override func becomeFirstResponder() -> Bool {
        guard !isInputCovered() else { return false }
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    /// The caret's line rect in screen coordinates, for anchoring a completion menu.
    func caretScreenRect() -> NSRect {
        firstRect(forCharacterRange: selectedRange(), actualRange: nil)
    }

    private var caretOnFirstLine: Bool {
        let caret = selectedRange()
        guard caret.length == 0 else { return false }
        return !(string as NSString).substring(to: caret.location).contains("\n") && visualLine(atEnd: false)
    }

    private var caretOnLastLine: Bool {
        let caret = selectedRange()
        guard caret.length == 0 else { return false }
        return !(string as NSString).substring(from: caret.location).contains("\n") && visualLine(atEnd: true)
    }

    /// Whether the caret sits on the first (or last) wrapped line of its paragraph.
    private func visualLine(atEnd: Bool) -> Bool {
        let caret = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
        let edge = NSRange(location: atEnd ? (string as NSString).length : 0, length: 0)
        let target = firstRect(forCharacterRange: edge, actualRange: nil)
        guard caret != .zero, target != .zero else { return true }
        return abs(caret.midY - target.midY) < max(2, caret.height / 2)
    }

    /// Vi normal mode's caret: a block on the character under it (a space's width at a
    /// line's end), under TextKit 2's text so the character stays legible.
    private func drawViBlock() {
        guard viShowsBlock, window?.firstResponder === self, let window, window.isKeyWindow, let font else { return }
        let selection = selectedRange()
        guard selection.length == 0 else { return }
        let text = string as NSString
        let onCharacter = selection.location < text.length && text.character(at: selection.location) != 10
        let range = onCharacter ? text.rangeOfComposedCharacterSequence(at: selection.location) : selection
        let screen = firstRect(forCharacterRange: range, actualRange: nil)
        guard screen != .zero else { return }
        var rect = convert(window.convertFromScreen(screen), from: nil)
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        if !onCharacter || rect.width < 1 { rect.size.width = space }
        viCaretColor.withAlphaComponent(0.45).setFill()
        rect.fill()
    }

    /// How the leading `/command` word is marked: a rounded tint behind a recognized one,
    /// a dotted underline under an unknown one.
    enum CommandMarkStyle: Equatable { case chip, dottedUnderline }

    /// Set by `ComposerEditorView`; drawn, not stored, so the plain-text draft and
    /// its undo stack stay untouched. (TextKit 2 draws no underline rendering attribute.)
    var commandMark: (range: NSTextRange, style: CommandMarkStyle, color: NSColor)? {
        didSet { needsDisplay = true }
    }

    private func drawCommandMark() {
        guard let commandMark, let layout = textLayoutManager else { return }
        let origin = textContainerOrigin
        layout.enumerateTextSegments(in: commandMark.range, type: .standard, options: .rangeNotRequired) { _, frame, _, _ in
            let word = frame.offsetBy(dx: origin.x, dy: origin.y)
            switch commandMark.style {
            case .chip:
                commandMark.color.setFill()
                NSBezierPath(roundedRect: word.insetBy(dx: -3.5, dy: 0.5), xRadius: 4.5, yRadius: 4.5).fill()
            case .dottedUnderline:
                let y = word.maxY - 2  // Flipped: just under the descenders.
                let line = NSBezierPath()
                line.move(to: NSPoint(x: word.minX + 1, y: y))
                line.line(to: NSPoint(x: word.maxX, y: y))
                line.lineWidth = 1.5
                line.lineCapStyle = .round
                line.setLineDash([0, 3.5], count: 2, phase: 0)
                commandMark.color.setStroke()
                line.stroke()
            }
            return true
        }
    }

    /// A placeholder is a phrase ending in "…", then comma-separated hints. These are its
    /// forms from longest to shortest: hints go from the last, whole, never cut mid-word.
    static func placeholderForms(_ text: String) -> [String] {
        guard let end = text.firstIndex(of: "…") else { return [text] }
        let phrase = String(text[...end])
        let hints = text[text.index(after: end)...].components(separatedBy: ", ")
        return hints.indices.reversed().map { phrase + hints[...$0].joined(separator: ", ") } + [phrase]
    }

    /// The longest form of `text` that fits `width`, else its shortest.
    static func fittedPlaceholder(_ text: String, width: CGFloat, font: NSFont) -> String {
        let forms = placeholderForms(text)
        return forms.first { styledPlaceholder($0, font: font).size().width <= width }
            ?? forms.last ?? text
    }

    /// Where a placeholder names a shortcut ("⌃s").
    static func shortcutRanges(in text: String) -> [Range<String.Index>] {
        text.ranges(of: #/[⌃⌥⇧⌘]\S+/#)
    }

    /// A shortcut's font within a placeholder in `font`: small, and the system's, since a
    /// reading font without the modifier symbols borrows oversized ones.
    static func shortcutFont(in font: NSFont) -> NSFont {
        .systemFont(ofSize: font.pointSize * 0.8)
    }

    static func styledPlaceholder(_ text: String, font: NSFont) -> NSMutableAttributedString {
        let styled = NSMutableAttributedString(string: text, attributes: [.font: font])
        for range in shortcutRanges(in: text) {
            styled.addAttribute(.font, value: shortcutFont(in: font), range: NSRange(range, in: text))
        }
        return styled
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCommandMark()  // Under the glyphs: the text view draws no background of its own.
        super.draw(dirtyRect)
        drawViBlock()
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let origin = NSPoint(
            x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0),
            y: textContainerOrigin.y)
        let width = bounds.width - 2 * origin.x
        guard width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let shown = Self.styledPlaceholder(
            Self.fittedPlaceholder(placeholder, width: width, font: font), font: font)
        shown.addAttributes(
            [.foregroundColor: placeholderColor, .paragraphStyle: style],
            range: NSRange(location: 0, length: shown.length))
        shown.draw(in: NSRect(origin: origin, size: NSSize(width: width, height: bounds.height)))
    }
}

extension ComposerTextView: ViBuffer {
    var viText: NSString { string as NSString }

    var viSelection: NSRange {
        get { selectedRange() }
        set {
            setSelectedRange(newValue)
            scrollRangeToVisible(newValue)
        }
    }

    func viReplace(_ range: NSRange, with text: String) {
        // Vi counts characters; a picture is one thing, changed whole or not at all.
        let range = range.length > 0 ? aroundPills(range)
            : NSRange(location: pill(holding: range.location).map(NSMaxRange) ?? range.location, length: 0)
        guard shouldChangeText(in: range, replacementString: text) else { return }
        replaceCharacters(in: range, with: text)
        didChangeText()
    }

    func viBeginChange() {
        breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
    }

    func viEndChange() {
        undoManager?.endUndoGrouping()
    }

    func viUndo() {
        if undoManager?.canUndo == true { undoManager?.undo() }
    }

    func viRedo() {
        if undoManager?.canRedo == true { undoManager?.redo() }
    }

    func viDeleteBackward() {
        deleteBackward(nil)
    }

    func viMoveRow(_ delta: Int) -> Bool {
        // On the first or last row moveUp/moveDown would jump to the text's edge instead.
        if delta < 0 ? caretOnFirstLine : caretOnLastLine { return false }
        let before = selectedRange()
        if delta < 0 { moveUp(nil) } else { moveDown(nil) }
        return selectedRange() != before
    }
}

/// The composer's scroll view and text view, made once per session and kept by it, so the
/// draft survives switching panes (the pane's SwiftUI views are rebuilt each time).
final class ComposerEditorView: NSScrollView {
    static let placeholder = "Message pcode… / for commands and skills, @ for files"
    static let newlineHint = "Shift-Return (⇧↩) for a new line"
    let textView: ComposerTextView
    /// The text's own height changed (typing, wrapping, a font change).
    var onContentHeightChange: ((CGFloat) -> Void)?
    private var typographySubscription: AnyCancellable?
    private var lastForeground: NSColor?
    private var lastAccent: NSColor?

    static let horizontalInset: CGFloat = 9
    /// Total space above and below the text, split between a fixed clip inset (the clip view
    /// stops short of the border, so scrolled text never runs flush against the focus ring)
    /// and the text container's inset (which scrolls with the text).
    static let verticalInset: CGFloat = 12
    static let clipInset: CGFloat = 6

    /// `verticalInset`, or the composer style's own.
    var verticalInset = ComposerEditorView.verticalInset {
        didSet {
            guard verticalInset != oldValue else { return }
            textView.textContainerInset.height = max(0, verticalInset - Self.clipInset)
            reportHeight()
        }
    }

    static func lineHeight(of font: NSFont) -> CGFloat { NSLayoutManager().defaultLineHeight(for: font) }

    init() {
        textView = ComposerTextView(usingTextLayoutManager: true)
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(
            width: Self.horizontalInset, height: Self.verticalInset - Self.clipInset)
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.placeholder = Self.placeholder
        textView.toolTip = Self.newlineHint
        textView.setAccessibilityHelp(Self.newlineHint)
        textView.setAccessibilityLabel("Message")
        textView.configureVi(.load())
        textView.textContentStorage?.delegate = self
        textView.trackImages()
        documentView = textView
        // The clip bands (`tile()`) belong to the scroll view: let drops there reach the text.
        registerForDraggedTypes(textView.readablePasteboardTypes)
        textView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(textFrameChanged), name: NSView.frameDidChangeNotification, object: textView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(textChanged), name: NSText.didChangeNotification, object: textView)
        applyFont(Typography.shared.snapshot)
        typographySubscription = Typography.shared.snapshotPublisher
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in self?.applyFont(snapshot) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyPlaceholder(_ text: String) {
        if textView.placeholder != text { textView.placeholder = text }
    }

    func applyColors(foreground: NSColor, accent: NSColor) {
        guard lastForeground != foreground || lastAccent != accent else { return }
        lastForeground = foreground
        lastAccent = accent
        textView.textColor = foreground
        textView.insertionPointColor = accent
        textView.pillAccent = accent
        textView.placeholderColor = foreground.withAlphaComponent(0.38)
        textView.typingAttributes[.foregroundColor] = foreground
        refreshCommandColor()
    }

    private var commandRange: NSRange?
    private var commandMode: ComposerDraftMode = .normal

    func updateCommandColor(for mode: ComposerDraftMode) {
        guard mode.isCommand || commandRange != nil else { return }
        let text = textView.string
        let token = mode.isCommand ? text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first : nil
        commandRange = token.map { NSRange($0.startIndex..<$0.endIndex, in: text) }
        commandMode = mode
        refreshCommandColor()
    }

    /// The command word's look: a recognized command gets the accent on a soft chip, one
    /// still being typed a dimmer accent, and an unknown one plain text over a dotted
    /// red underline. Rendering attributes and drawn marks leave the plain-text draft,
    /// undo stack and typing attributes alone.
    private func refreshCommandColor() {
        guard let layout = textView.textLayoutManager else { return }
        layout.removeRenderingAttribute(.foregroundColor, for: layout.documentRange)
        guard let commandRange, let lastAccent, let content = layout.textContentManager,
              let start = content.location(layout.documentRange.location, offsetBy: commandRange.location),
              let end = content.location(start, offsetBy: commandRange.length),
              let range = NSTextRange(location: start, end: end) else {
            textView.commandMark = nil
            return
        }
        switch commandMode {
        case .command:
            layout.addRenderingAttribute(.foregroundColor, value: lastAccent, for: range)
            textView.commandMark = (range, .chip, lastAccent.withAlphaComponent(0.15))
        case .partialCommand:
            layout.addRenderingAttribute(.foregroundColor, value: lastAccent.withAlphaComponent(0.7), for: range)
            textView.commandMark = nil
        case .unknownCommand:
            textView.commandMark = (range, .dottedUnderline, NSColor.systemRed.withAlphaComponent(0.85))
        case .normal, .shell:
            textView.commandMark = nil
        }
    }

    private func applyFont(_ snapshot: TypographySnapshot) {
        let font = snapshot.proseNSFont()
        textView.font = font
        textView.typingAttributes[.font] = font
        refreshCommandColor()
        reportHeight()
    }

    /// The text's height with its insets: what the composer grows to, up to its cap.
    var contentHeight: CGFloat {
        let lineHeight = textView.font.map(Self.lineHeight) ?? 18
        if textView.string.isEmpty {
            return ceil(lineHeight + 2 * verticalInset)
        }
        return ceil(max(lineHeight, textBottom ?? lineHeight) + 2 * verticalInset)
    }

    /// Where the laid-out text ends, read from the last layout fragment (and the extra line
    /// after a trailing newline). Not `usageBoundsForTextContainer`: TextKit 2 grows that
    /// as text is added but keeps the old height after lines are deleted.
    private var textBottom: CGFloat? {
        guard let layout = textView.textLayoutManager else { return nil }
        var bottom: CGFloat?
        layout.enumerateTextLayoutFragments(
            from: layout.documentRange.endLocation,
            options: [.reverse, .ensuresLayout, .ensuresExtraLineFragment]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            let lines = fragment.textLineFragments.map { frame.minY + $0.typographicBounds.maxY }
            bottom = max(frame.maxY, lines.max() ?? frame.maxY)
            return false
        }
        return bottom
    }

    @objc private func textFrameChanged() { reportHeight() }

    /// Every edit reports, deletions included: the text view never shrinks below the clip
    /// view, which is as tall as the last report, so its frame alone only signals growth.
    @objc private func textChanged() { reportHeight() }

    func reportHeight() { onContentHeightChange?(contentHeight) }

    /// Replace the whole draft, caret at the end.
    func replaceText(with text: String) {
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textView.didChangeText()
        reportHeight()
    }

    /// Empty the draft. `undoable` (Ctrl+C) goes through the text system, so ⌘Z
    /// brings the text back; a send just resets it.
    func clearText(undoable: Bool = false) {
        let all = NSRange(location: 0, length: (textView.string as NSString).length)
        if undoable, all.length > 0, textView.shouldChangeText(in: all, replacementString: "") {
            textView.replaceCharacters(in: all, with: "")
        } else {
            textView.string = ""
        }
        textView.didChangeText()
        textView.resetViMode()
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
        textView.sizeToFit()
        reportHeight()
    }

    override func layout() {
        super.layout()
        reportHeight()
    }

    override func tile() {
        super.tile()
        var frame = contentView.frame
        let inset = min(Self.clipInset, max(0, frame.height / 2))
        frame.origin.y += inset
        frame.size.height -= 2 * inset
        contentView.frame = frame
        window?.invalidateCursorRects(for: self)
    }

    // The clip bands above and below the text still act as the text: clicks place the
    // caret, the pointer is an I-beam and drops land in the draft.

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? textView : hit
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let clip = contentView.frame
        let top = NSRect(x: clip.minX, y: clip.maxY, width: clip.width, height: max(0, bounds.maxY - clip.maxY))
        let bottom = NSRect(x: clip.minX, y: bounds.minY, width: clip.width, height: max(0, clip.minY - bounds.minY))
        for band in [top, bottom] where !band.isEmpty {
            addCursorRect(band, cursor: .iBeam)
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        textView.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        textView.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        textView.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        textView.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        textView.performDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        textView.concludeDragOperation(sender)
    }
}

extension ComposerEditorView: NSTextContentStorageDelegate {
    /// Show each picture's path as a pill. Only what is laid out changes, and it must stay as
    /// long as the text it stands for: the pill, then characters with no width.
    func textContentStorage(_ storage: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard let text = storage.textStorage, NSMaxRange(range) <= text.length else { return nil }
        let pills = (textView.images.map { ($0.range, $0.mark, PromptImages.imageSymbol) }
            + textView.lines.map { ($0.range, $0.reference.label, PromptImages.linesSymbol) })
            .filter { NSLocationInRange($0.0.location, range) && NSMaxRange($0.0) <= NSMaxRange(range) }
        guard !pills.isEmpty else { return nil }
        let shown = NSMutableAttributedString(attributedString: text.attributedSubstring(from: range))
        let font = textView.font ?? .systemFont(ofSize: 13)
        for (covered, label, symbol) in pills {
            let pill = NSMutableAttributedString(
                attachment: PromptImages.pill(label, symbol: symbol, font: font, accent: textView.pillAccent))
            pill.addAttribute(.font, value: font, range: NSRange(location: 0, length: 1))
            pill.append(NSAttributedString(
                string: String(repeating: "\u{2060}", count: covered.length - 1),
                attributes: [.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear]))
            shown.replaceCharacters(
                in: NSRange(location: covered.location - range.location, length: covered.length), with: pill)
        }
        return NSTextParagraph(attributedString: shown)
    }
}

/// Mounts a session's editor view in SwiftUI and reports how tall its text wants to be.
struct ComposerEditor: FillingRepresentable {
    let editor: ComposerEditorView
    let foreground: NSColor
    let accent: NSColor
    @Binding var contentHeight: CGFloat
    @Binding var isFocused: Bool
    /// Replaces the stock placeholder (Conductor's, or what Enter does while a turn runs).
    var placeholder: String = ComposerEditorView.placeholder
    var verticalInset: CGFloat = ComposerEditorView.verticalInset

    func makeNSView(context: Context) -> ComposerEditorView {
        editor.removeFromSuperview()  // Still in the pane view being torn down.
        editor.applyColors(foreground: foreground, accent: accent)
        editor.applyPlaceholder(placeholder)
        editor.verticalInset = verticalInset
        let heightBinding = _contentHeight
        let focusBinding = _isFocused
        editor.onContentHeightChange = { height in
            guard abs(height - heightBinding.wrappedValue) > 0.5 else { return }
            DispatchQueue.main.async { heightBinding.wrappedValue = height }
        }
        editor.textView.onFocusChange = { focused in
            DispatchQueue.main.async { focusBinding.wrappedValue = focused }
        }
        DispatchQueue.main.async { [weak editor] in
            guard let editor else { return }
            editor.reportHeight()
            focusBinding.wrappedValue = editor.textView.window?.firstResponder === editor.textView
        }
        return editor
    }

    func updateNSView(_ nsView: ComposerEditorView, context: Context) {
        nsView.applyColors(foreground: foreground, accent: accent)
        nsView.applyPlaceholder(placeholder)
        nsView.verticalInset = verticalInset
    }
}
