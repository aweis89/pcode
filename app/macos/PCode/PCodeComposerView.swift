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
/// With `editing_mode vi`, `PCodeViEngine` takes keys first: normal, visual and insert
/// modes, `vi_escape_sequence`, and the `vi_key_prefix` leader for `bindings.json` shortcuts.
///
/// Ctrl+D is left to `NSTextView` (delete forward): the terminal's "exit on an empty
/// prompt" has no place in a pane you close with ⌘W, and its busy-cancel is Ctrl+C's.
///
/// Hooks for later phases are the `on…` closures below: each returns whether it handled
/// the event, and the default (nil) leaves it to `NSTextView`.
final class PCodeComposerTextView: NSTextView {
    enum Action: Equatable {
        case submit
        case interruptSubmit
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
    /// Whether the completion menu is open (it takes Tab, arrows, Escape, Ctrl+L/N/P).
    var isMenuOpen: () -> Bool = { false }
    /// Paste or drop of an image or files (`PCodePastedImage`). True when taken.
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
    /// First-responder transitions so the composer card can subtly accent its border.
    var onFocusChange: ((Bool) -> Void)?

    /// What `event` does in the composer, or nil for `NSTextView`'s own handling.
    static func action(
        keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
        onFirstLine: Bool, onLastLine: Bool, menuOpen: Bool = false,
        shortcutKey: String? = nil, shortcuts: PCodeShortcutStore = .shared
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
    private(set) var vi: PCodeViEngine?
    /// The key pressed after the vi leader (`vi_key_prefix`).
    var onViLeader: ((String) -> Void)?
    /// The vi leader was pressed: show what can follow it.
    var onViLeaderPending: (() -> Void)?
    private var viCaretColor = NSColor.textColor

    func configureVi(_ settings: PCodeViSettings) {
        if !viObserving {
            viObserving = true
            // Settings › Advanced applies to composers already open.
            NotificationCenter.default.addObserver(
                self, selector: #selector(viSettingsChanged), name: PCodeViSettings.didChange, object: nil)
            // The block caret, like the bar, shows only in the key window.
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(viWindowKeyChanged(_:)), name: name, object: nil)
            }
        }
        // Unchanged settings keep the engine, and with it the mode and register.
        guard vi?.settings != (settings.enabled ? settings : nil) else { return }
        let hadVi = vi != nil
        vi = settings.enabled ? PCodeViEngine(settings: settings) : nil
        vi?.onModeChange = { [weak self] mode in
            guard let self else { return }
            // Each stay in insert mode is its own undo step, as vim's.
            self.breakUndoCoalescing()
            self.viModeChanged()
            self.onViModeChange?(mode)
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
    var onViModeChange: ((PCodeViEngine.Mode) -> Void)?

    /// Whether keys type text: always without vi, else only in insert mode.
    var viInserting: Bool { vi.map { $0.mode == .insert } ?? true }

    @objc private func viWindowKeyChanged(_ note: Notification) {
        if vi != nil, note.object as? NSWindow === window { needsDisplay = true }
    }

    /// A fresh prompt starts in insert mode, as the terminal's does after a send.
    func resetViMode() {
        vi?.reset()
    }

    private var viShowsBlock: Bool { vi.map { $0.mode != .insert } ?? false }

    /// Normal mode hides the bar caret for a block drawn over the character (`draw(_:)`).
    private func viModeChanged() {
        super.insertionPointColor = viShowsBlock ? .clear : viCaretColor
        needsDisplay = true
    }

    override var insertionPointColor: NSColor? {
        get { super.insertionPointColor }
        set {
            viCaretColor = newValue ?? .textColor
            super.insertionPointColor = viShowsBlock ? .clear : newValue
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
        switch vi.handle(PCodeViKey(event: event), in: self) {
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
               shortcutKey: PCodeShortcut.key(of: event))
        {
            if action == .newline {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if onAction?(action) == true { return }
            if action == .historyPrevious || action == .historyNext || action == .escape || action == .nextThread {
                return super.keyDown(with: event)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Ctrl+key chords (and the Insert File / plan shortcuts) arrive here first when a menu item claims them.
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let shortcuts = PCodeShortcutStore.shared
        if window?.firstResponder === self, !hasMarkedText(),
           mods == .control || shortcuts.matches(.insertFile, event) || shortcuts.matches(.togglePlan, event),
           let action = Self.action(
               keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags, onFirstLine: false, onLastLine: false,
               menuOpen: isMenuOpen(), shortcutKey: PCodeShortcut.key(of: event)),
           action != .newline
        {
            return onAction?(action) == true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        // Text wins whenever there is any (`PCodePastedImage.prefersImage`).
        let board = NSPasteboard.general
        if PCodePastedImage.prefersImage(board), onPasteImage?(board) == true { return }
        pasteAsPlainText(sender)
    }

    /// A plain-text view turns Paste off for an image-only pasteboard, and the menu then
    /// never calls `paste(_:)`: keep it on when the composer can name the image.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), PCodePastedImage.prefersImage(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    /// Images and files can be dropped too (they are named by path).
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.fileURL, .png, .tiff]
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // A dropped file or image is named by path, as the terminal types a dropped file.
        let board = sender.draggingPasteboard
        if PCodePastedImage.canPaste(board), onPasteImage?(board) == true {
            window?.makeFirstResponder(self)
            return true
        }
        return super.performDragOperation(sender)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChange?(string, selectedRange())
    }

    /// The caret moved without the text changing (a click, an arrow key).
    var onCaretMove: (() -> Void)?

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?()
        onFocusChange?(window?.firstResponder === self)
    }

    override func becomeFirstResponder() -> Bool {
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

    /// Set by `PCodeComposerEditorView`; drawn, not stored, so the plain-text draft and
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
        (placeholder as NSString).draw(
            in: NSRect(origin: origin, size: NSSize(width: width, height: bounds.height)),
            withAttributes: [.font: font, .foregroundColor: placeholderColor, .paragraphStyle: style])
    }
}

extension PCodeComposerTextView: PCodeViBuffer {
    var viText: NSString { string as NSString }

    var viSelection: NSRange {
        get { selectedRange() }
        set {
            setSelectedRange(newValue)
            scrollRangeToVisible(newValue)
        }
    }

    func viReplace(_ range: NSRange, with text: String) {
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
final class PCodeComposerEditorView: NSScrollView {
    static let placeholder = "Message pcode… @ for files"
    static let newlineHint = "Shift-Return (⇧↩) for a new line"
    let textView: PCodeComposerTextView
    /// The text's own height changed (typing, wrapping, a font change).
    var onContentHeightChange: ((CGFloat) -> Void)?
    private var typographySubscription: AnyCancellable?
    private var lastForeground: NSColor?
    private var lastAccent: NSColor?

    static let horizontalInset: CGFloat = 9
    static let verticalInset: CGFloat = 12

    init() {
        textView = PCodeComposerTextView(usingTextLayoutManager: true)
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
        textView.textContainerInset = NSSize(width: Self.horizontalInset, height: Self.verticalInset)
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.placeholder = Self.placeholder
        textView.toolTip = Self.newlineHint
        textView.setAccessibilityHelp(Self.newlineHint)
        textView.setAccessibilityLabel("Message")
        textView.configureVi(.load())
        documentView = textView
        textView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(textFrameChanged), name: NSView.frameDidChangeNotification, object: textView)
        applyFont(PCodeTypography.shared.snapshot)
        typographySubscription = PCodeTypography.shared.snapshotPublisher
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in self?.applyFont(snapshot) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyColors(foreground: NSColor, accent: NSColor) {
        guard lastForeground != foreground || lastAccent != accent else { return }
        lastForeground = foreground
        lastAccent = accent
        textView.textColor = foreground
        textView.insertionPointColor = accent
        textView.placeholderColor = foreground.withAlphaComponent(0.38)
        textView.typingAttributes[.foregroundColor] = foreground
        refreshCommandColor()
    }

    private var commandRange: NSRange?
    private var commandMode: PCodeComposerDraftMode = .normal

    func updateCommandColor(for mode: PCodeComposerDraftMode) {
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

    private func applyFont(_ snapshot: PCodeTypographySnapshot) {
        let font = snapshot.proseNSFont()
        textView.font = font
        textView.typingAttributes[.font] = font
        refreshCommandColor()
        reportHeight()
    }

    /// The text's height with its insets: what the composer grows to, up to its cap.
    var contentHeight: CGFloat {
        let lineHeight = (textView.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 18)
        var used = lineHeight
        if let layout = textView.textLayoutManager {
            layout.ensureLayout(for: layout.documentRange)
            used = max(lineHeight, layout.usageBoundsForTextContainer.height)
        }
        return ceil(used + 2 * Self.verticalInset)
    }

    @objc private func textFrameChanged() { reportHeight() }

    func reportHeight() { onContentHeightChange?(contentHeight) }

    override func layout() {
        super.layout()
        reportHeight()
    }
}

/// Mounts a session's editor view in SwiftUI and reports how tall its text wants to be.
struct PCodeComposerEditor: NSViewRepresentable {
    let editor: PCodeComposerEditorView
    let foreground: NSColor
    let accent: NSColor
    @Binding var contentHeight: CGFloat
    @Binding var isFocused: Bool

    func makeNSView(context: Context) -> PCodeComposerEditorView {
        editor.removeFromSuperview()  // Still in the pane view being torn down.
        editor.applyColors(foreground: foreground, accent: accent)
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

    func updateNSView(_ nsView: PCodeComposerEditorView, context: Context) {
        nsView.applyColors(foreground: foreground, accent: accent)
    }
}

/// Visual mode of the current draft text for subtle composer border and badge cues.
enum PCodeComposerDraftMode: Equatable {
    case normal
    case shell
    /// The first word names a command (or alias) the catalog knows.
    case command
    /// A `/` word still being typed that some command name starts with.
    case partialCommand
    /// A finished `/` word no command answers to (`/wrong`, `/wrong args`).
    case unknownCommand

    var isCommand: Bool { self == .command || self == .partialCommand || self == .unknownCommand }

    static func classify(_ raw: String, catalog: PCodeCommandCatalog) -> Self {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .normal }
        if PCodeComposerSession.isShellCommand(trimmed) { return .shell }
        guard trimmed.hasPrefix("/"), !PCodeComposerSession.isPathPrompt(trimmed, catalog: catalog),
              let first = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init)
        else { return .normal }
        if catalog.recognizes(first) { return .command }
        // Nothing typed after the word yet: it may still grow into a command name.
        let stillTyping = trimmed == first && !(raw.last?.isWhitespace ?? false)
        if stillTyping, catalog.hasCommand(startingWith: first) { return .partialCommand }
        return catalog.knowsSessionCommands ? .unknownCommand : .partialCommand
    }
}

/// The toolbar badge for a `/command` draft: what a recognized one does (truncating first
/// when the toolbar is tight), or that an unknown one names nothing. Observes only the
/// draft's command word, so typing redraws the badge rather than the whole pane.
struct PCodeComposerCommandBadge: View {
    @ObservedObject var draft: PCodeComposerDraftCommand
    let recognized: Bool
    let catalog: PCodeCommandCatalog
    let accent: NSColor
    let isDark: Bool

    var body: some View {
        let word = draft.word ?? "/"
        if recognized {
            let command = catalog.find(word)
            // An alias shows what it runs (`/resume` → `/switch`); a router-answered
            // terminal command has no entry, so it shows its own name.
            let title = command.map { $0.name == word ? $0.description : "\($0.name) · \($0.description)" } ?? word
            badge(icon: "checkmark.circle.fill", title: title.isEmpty ? word : title, tint: Color(nsColor: accent))
                .frame(maxWidth: 260, alignment: .leading)
                .help(command.map { "\($0.name): \($0.description)" } ?? word)
                .accessibilityLabel("Command \(command?.name ?? word)")
        } else {
            let excluded = catalog.excludedCommands.contains(word)
            badge(icon: "questionmark.circle", title: excluded ? "Not available here" : "Unknown command", tint: .red)
                .fixedSize(horizontal: true, vertical: false)
                .help(excluded
                      ? "\(word) isn't available in this session."
                      : "pcode has no \(word) command. Type / to see the ones it has.")
                .accessibilityLabel(excluded ? "\(word) not available here" : "Unknown command \(word)")
        }
    }

    private func badge(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(tint.opacity(0.95))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(tint.opacity(isDark ? 0.16 : 0.12)))
        .accessibilityElement(children: .combine)
    }
}

/// Display components for the composer toolbar's model pill.
struct PCodeComposerModelPillDisplay: Equatable {
    let provider: String?
    let model: String
    let isTeam: Bool
    let worker: String?
}

/// Shared model pill label for both the live native composer and the dormant closed-session tray.
struct PCodeComposerModelPillLabel: View {
    let display: PCodeComposerModelPillDisplay
    let isRateLimitFallback: Bool
    let showsChevron: Bool
    let isDark: Bool

    var body: some View {
        HStack(spacing: 3.5) {
            if isRateLimitFallback {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.orange.opacity(0.9))
            }
            if display.isTeam {
                Image(systemName: "person.2")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.75))
            } else if let provider = display.provider {
                Text(provider)
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(display.model)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if let worker = display.worker {
                Text("→")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.55))
                Text(worker)
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if showsChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.5))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(
                    isRateLimitFallback
                        ? Color.orange.opacity(isDark ? 0.10 : 0.08)
                        : Color.clear
                )
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isRateLimitFallback
                        ? Color.orange.opacity(isDark ? 0.62 : 0.55)
                        : Color.clear,
                    lineWidth: isRateLimitFallback ? 0.85 : 0
                )
        )
        .contentShape(Capsule())
    }
}

/// Keep native button focus and press feedback. Hover changes only the fill, without motion.
private struct PCodeComposerControl: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            .background(Capsule().fill(Color.primary.opacity(enabled && hovering ? 0.09 : 0)))
            .overlay {
                if contrast == .increased {
                    Capsule().strokeBorder(Color.secondary).allowsHitTesting(false)
                }
            }
            .onHover { hovering = $0 }
    }
}

/// A native-composer session pane: the transcript above, and below it an opaque composer
/// tray with an elevated card, integrated toolbar (model, context, files, send mode,
/// send/stop), and a quiet activity row that appears only while work or a plan is active.
struct PCodeNativeSessionPaneContent: View {
    @EnvironmentObject var ghostty: Ghostty.App
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    /// False for a non-interactive snapshot; true for both the active pane and interactive Peek.
    var interactive = true
    /// True where the pane has a Session Inspector to jump into (false in Peek).
    var canOpenInspector = true
    /// Fired when the user focuses the composer, opens a popover/picker, or edits inside Peek
    /// so Peek pins itself and won't auto-dismiss on mouse-out.
    var onInteract: (() -> Void)? = nil
    /// Optional background override (e.g. Conductor's lifted side-card surface) so the
    /// transcript, dissolve fade, and composer tray blend seamlessly with the card chrome.
    var surfaceBackground: NSColor? = nil
    /// Set only in the workspace's own detail pane, where the empty-pane block shows.
    @Environment(\.pcodeWorkspace) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentHeight: CGFloat = 40
    @State private var isFocused = false
    @State private var sandboxPopoverShown = false
    @State private var effortPopoverShown = false
    @State private var agentsPopoverShown = false
    @State private var mcpPopoverShown = false
    /// The plan's checklist as a popover on the strip's meter, where the pane has no room
    /// for the card (`session.planCardPinned`).
    @State private var planPopoverShown = false
    /// Measured height of the upper transcript region so the gutter card never pushes or
    /// overflows a short pane.
    @State private var transcriptHeight: CGFloat = 0
    /// The reading column follows the font, and the plan card sits beside that column.
    @ObservedObject private var typography = PCodeTypography.shared

    /// A `700pt` text column (`14pt` inset each side), centered like the transcript's
    /// prose column, which sits inside it at its narrower reading measure.
    static let maxCardWidth: CGFloat = PCodeTranscriptDocumentView.maxContentWidth + 28

    /// `maxCardWidth`, widened to keep the card as wide as a prose column the user widened
    /// past it (Settings > Prose Width), so replies still sit square under the composer.
    /// Only that setting widens it: a column grown by font size or Mono style keeps the stock card.
    static func cardWidth(for typography: PCodeTypographySnapshot) -> CGFloat {
        guard typography.proseWidth > PCodeTypography.defaultProseWidth else { return maxCardWidth }
        return max(maxCardWidth, PCodeTranscriptDocumentView.readingMeasures(for: typography).prose + 28)
    }
    static let horizontalPadding: CGFloat = 16
    static let cornerRadius: CGFloat = 15
    private static let toolbarHeight: CGFloat = 38
    /// Gap between the strip and the card in the tray's `VStack`.
    private static let stripCardSpacing: CGFloat = 6
    /// Room above the strip's pills so they breathe cleanly above the card.
    private static let stripShelfTopPadding: CGFloat = 2

    private var baseBackgroundNSColor: NSColor {
        surfaceBackground ?? NSColor(ghostty.config.backgroundColor)
    }

    private var baseBackgroundColor: Color {
        Color(nsColor: baseBackgroundNSColor)
    }

    private var theme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: baseBackgroundNSColor,
            foreground: NSColor(ghostty.config.foregroundColor))
    }

    private var colorScheme: ColorScheme {
        theme.isDark ? .dark : .light
    }

    private var cardSurfaceColor: Color {
        let base = baseBackgroundNSColor
        let lifted = theme.isDark
            ? base.blended(withFraction: 0.065, of: .white)
            : base.blended(withFraction: 0.035, of: theme.foreground)
        return Color(nsColor: lifted ?? theme.promptBackground)
    }

    private var draftMode: PCodeComposerDraftMode { session.draftMode }

    private var hasDraft: Bool { session.hasDraft }

    @Environment(\.colorSchemeContrast) private var contrast

    private var cardBorderColor: Color {
        switch draftMode {
        case .shell:
            return Color.orange.opacity(theme.isDark ? 0.50 : 0.55)
        case .unknownCommand:
            return Color.red.opacity(theme.isDark ? 0.42 : 0.45)
        case .command:
            return Color(nsColor: theme.accent).opacity(contrast == .increased ? 0.9 : (isFocused ? 0.50 : 0.28))
        case .normal, .partialCommand:
            if isFocused {
                return Color(nsColor: theme.accent).opacity(contrast == .increased ? 0.85 : 0.32)
            }
            return ghostty.config.foregroundColor.opacity(theme.isDark ? 0.10 : 0.11)
        }
    }

    private var showsActivityStrip: Bool {
        let status = session.composerStatus
        let hasBtw = !session.isConductor
            && (status.btwRunning > 0 || status.btwReady > 0 || session.btwThreadCount > 0
                || session.btwDrawer.isOpen)
        return status.busy
            || status.starting
            || !session.state.plan.isEmpty
            || session.mcpState.shouldShowIndicator
            || !status.cacheNote.isEmpty
            || status.steeringPending > 0
            || status.queued > 0
            || status.jobs > 0
            || !pane.commandsStore.postTurnFailedJobIDs.isEmpty
            || hasBtw
    }

    private var activeModel: String {
        !session.state.model.isEmpty ? session.state.model : pane.modelName
    }

    private var activeRateLimitFallbackFrom: String {
        if !session.state.model.isEmpty {
            return session.state.rateLimitFallbackFrom
        }
        return pane.rateLimitFallbackFrom
    }

    private var activeTeam: PCodeModelTeamInfo? {
        if !session.state.model.isEmpty {
            return session.state.team
        }
        return pane.team
    }

    /// Keep arbitrary model IDs intact; only style the versioned GPT family.
    static func modelLabel(_ name: String) -> String {
        guard name.hasPrefix("gpt-"), name.dropFirst(4).first?.isNumber == true else { return name }
        let parts = name.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, parts[2].allSatisfy(\.isLetter) else { return "GPT-" + name.dropFirst(4) }
        return "GPT-\(parts[1]) \(parts[2].capitalized)"
    }

    static func modelPillDisplay(
        model: String,
        team: PCodeModelTeamInfo?
    ) -> PCodeComposerModelPillDisplay? {
        let parts = PCodeSessionMetadataDisplay.splitModel(model)
        guard !parts.name.isEmpty else { return nil }
        return PCodeComposerModelPillDisplay(
            provider: team == nil ? parts.provider : nil,
            model: modelLabel(parts.name),
            isTeam: team != nil,
            worker: team?.shortWorker
        )
    }

    static func contextLabel(_ text: String) -> String {
        guard text.hasSuffix("/?") else { return text }
        let used = text.dropLast(2).trimmingCharacters(in: .whitespaces)
        return used.isEmpty ? text : "\(used) tokens"
    }

    static func modelPillTooltip(
        model: String,
        team: PCodeModelTeamInfo?,
        rateLimitFallbackFrom: String,
        interactive: Bool
    ) -> String {
        let isFallback = !rateLimitFallbackFrom.isEmpty
        if let team {
            if isFallback {
                let base = "Team \(team.spec) (\(team.lead) → \(team.worker)), now \(model), switched from \(rateLimitFallbackFrom) due to rate limit"
                return interactive ? "\(base) — click to change model (\(PCodeShortcutAction.modelHint))" : base
            }
            let base = "Team \(team.spec): \(team.lead) → \(team.worker)"
            return interactive ? "\(base) — click to change model (\(PCodeShortcutAction.modelHint))" : base
        }
        if isFallback {
            let base = "\(model) — switched from \(rateLimitFallbackFrom) due to rate limit"
            return interactive ? "\(base) — click to change model (\(PCodeShortcutAction.modelHint))" : base
        }
        return interactive ? "Switch model (\(PCodeShortcutAction.modelHint)) — \(model)" : model
    }

    private var activeEffort: String {
        !session.state.effort.isEmpty ? session.state.effort : pane.modelEffort
    }

    private var activeContext: String {
        !session.state.context.isEmpty ? session.state.context : pane.contextUsage
    }

    private var draftProject: PCodeDraftProjectControls? {
        guard interactive, pane.isBlank, !session.isConductor, let workspace else { return nil }
        return PCodeDraftProjectControls(workspace: workspace, pane: pane, session: session)
    }

    var body: some View {
        GeometryReader { geometry in
            let maxEditor = max(40, geometry.size.height * 0.36)
            let cardWidth = min(max(0, geometry.size.width - 2 * Self.horizontalPadding), Self.cardWidth(for: typography.snapshot))
            let planCardWidth = PCodePlanCardLayout.cardWidth(
                paneWidth: geometry.size.width, typography: typography.snapshot)
            let showsPlanCard = interactive && session.planCardPinned && !session.state.plan.isEmpty
                && planCardWidth != nil
            VStack(spacing: 0) {
                // Upper region: transcript, ending cleanly above the composer tray.
                ZStack(alignment: .bottom) {
                    PCodeMainWindowTranscriptView(
                        sessionID: pane.sessionID,
                        hostID: session.hostID,
                        bottomContentInset: 0,
                        nativePane: pane,
                        surfaceBackground: surfaceBackground)

                    // Soft bottom dissolve so scrolled lines melt into the composer tray.
                    LinearGradient(
                        colors: [
                            baseBackgroundColor.opacity(0),
                            baseBackgroundColor,
                        ],
                        startPoint: .top,
                        endPoint: .bottom)
                        .frame(height: 14)
                        .allowsHitTesting(false)

                    // An empty state, not transcript content: it fades as the pane
                    // stops being blank and never scrolls into history.
                    if interactive, pane.isBlank, let workspace {
                        if session.isConductor {
                            PCodeConductorEmptyView(
                                workspace: workspace, transcript: session.transcript, theme: theme)
                                .transition(.opacity)
                        } else {
                            PCodeEmptyPaneView(
                                workspace: workspace, pane: pane, transcript: session.transcript, theme: theme)
                                .transition(.opacity)
                        }
                    }
                }
                .animation(
                    PCodeMotion.overlay(isOpen: pane.isBlank, reduceMotion: reduceMotion),
                    value: pane.isBlank)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { transcriptHeight = $0 }
                .overlay(alignment: .bottomTrailing) {
                    ZStack(alignment: .bottomTrailing) {
                        if showsPlanCard, let planCardWidth {
                            let maxListHeight = PCodePlanCardLayout.cardListMaxHeight(
                                transcriptHeight: transcriptHeight)
                            if maxListHeight > 0 {
                                planCard(maxListHeight: maxListHeight)
                                    .frame(width: planCardWidth)
                                    .padding(.trailing, PCodePlanCardLayout.trailingMargin)
                                    .padding(.bottom, PCodePlanCardLayout.bottomMargin)
                                    .transition(PCodeMotion.popoverTransition(
                                        anchor: .bottomTrailing, upward: true, reduceMotion: reduceMotion))
                            }
                        }
                    }
                    .animation(
                        PCodeMotion.popover(isOpen: showsPlanCard, reduceMotion: reduceMotion),
                        value: showsPlanCard)
                }
                .zIndex(0)

                // Lower region: opaque composer tray (popovers overflow upward over the transcript).
                VStack(spacing: Self.stripCardSpacing) {
                    cards
                    // Always laid out, empty when idle: toggling the row would resize the
                    // tray and jolt the transcript above it (e.g. as the host starts up).
                    PCodeNativeActivityStrip(
                        draftProject: draftProject,
                        sessionID: pane.sessionID,
                        status: session.composerStatus,
                        startedAt: session.phaseStartedAt,
                        tasks: session.state.plan,
                        mcp: session.mcpState,
                        mcpPopoverShown: $mcpPopoverShown,
                        planPopoverShown: $planPopoverShown,
                        planShown: showsPlanCard || planPopoverShown,
                        interactive: interactive,
                        session: session,
                        btwDrawer: session.btwDrawer,
                        commandsStore: pane.commandsStore,
                        showsThinking: pane.showsThinking,
                        colorScheme: colorScheme,
                        onTogglePlan: interactive ? { togglePlan(cardFits: planCardWidth != nil) } : nil,
                        onOpenJobsPill: (interactive && canOpenInspector) ? {
                            workspace?.dismissDockedConductorIfNeeded()
                            pane.flushDeferredInspectorEvents()
                            let targetID = pane.commandsStore.postTurnFailedJobIDs.last
                                ?? pane.commandsStore.commands.first(where: { $0.isRunning && $0.isBackgroundJob })?.id
                            pane.commandsStore.clearPostTurnFailedJobs()
                            pane.inspectorState.openCommand(callID: targetID)
                        } : nil)
                        .padding(.horizontal, 8)
                        .padding(.top, Self.stripShelfTopPadding)
                        // The thinking toggle is always there when interactive.
                        .accessibilityHidden(!showsActivityStrip && !interactive)
                        .zIndex(1)
                    composerCard(editorHeight: min(maxEditor, contentHeight))
                        .overlay(alignment: .topLeading) {
                            if interactive {
                                PCodeComposerCompletionLayer(
                                    completion: session.completion,
                                    maxWidth: cardWidth,
                                    anchorX: { session.menuAnchorX() },
                                    onAccept: { session.takeRow($0) })
                            }
                        }
                        .zIndex(2)
                }
                .frame(width: cardWidth)
                .overlay(alignment: .top) {
                    // The guide sits on the ZStack: SwiftUI drops one on content inside an `if`.
                    ZStack {
                        if let toast = session.toast {
                            toastPill(toast)
                                .fixedSize(horizontal: false, vertical: true)
                                .allowsHitTesting(false)
                                .transition(PCodeMotion.toastTransition(reduceMotion: reduceMotion))
                        }
                    }
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                }
                .padding(.top, 6)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity)
                .background(baseBackgroundColor)
                .zIndex(1)
            }
            .background(baseBackgroundColor)
            .environment(\.colorScheme, colorScheme)
            .animation(PCodeMotion.disclosure(reduceMotion: reduceMotion), value: contentHeight)
            .animation(
                PCodeMotion.toast(isVisible: session.toast != nil, reduceMotion: reduceMotion),
                value: session.toast)
            .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: isFocused)
            .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: draftMode)
            .onChange(of: session.mcpState.shouldShowIndicator) { _, visible in
                if !visible { mcpPopoverShown = false }
            }
            .onChange(of: session.state.plan.isEmpty) { _, empty in
                if empty { planPopoverShown = false }
            }
            .onChange(of: planCardWidth != nil) { _, cardFits in
                PCodePlanCardLayout.reconcileForWidth(
                    pinned: &session.planCardPinned,
                    popoverShown: &planPopoverShown,
                    cardFits: cardFits)
            }
            .onChange(of: session.planToggleToken) { _, _ in
                if interactive { togglePlan(cardFits: planCardWidth != nil) }
            }
            .onChange(of: isFocused) { _, focused in
                if focused { onInteract?() }
            }
            .onChange(of: effortPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: agentsPopoverShown) { _, shown in
                syncPopoverCount()
                if shown {
                    pane.flushDeferredInspectorEvents()
                    onInteract?()
                }
            }
            .onChange(of: sandboxPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: mcpPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: planPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: session.modelPopover != nil) { _, shown in
                if shown { onInteract?() }
            }
            .onChange(of: session.filePicker != nil) { _, shown in
                if shown { onInteract?() }
            }
            .onChange(of: session.btwDrawer.isOpen) { _, open in
                if open { onInteract?() }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    onInteract?()
                }
            )
            .onAppear {
                syncPopoverCount()
                consumePendingPopover()
            }
            .onChange(of: session.pendingPopover) { _, _ in
                consumePendingPopover()
            }
            .onDisappear {
                session.uiPopoverOpenCount = 0
            }
        }
    }

    private func syncPopoverCount() {
        session.uiPopoverOpenCount = (effortPopoverShown ? 1 : 0)
            + (agentsPopoverShown ? 1 : 0)
            + (sandboxPopoverShown ? 1 : 0)
            + (mcpPopoverShown ? 1 : 0)
            + (planPopoverShown ? 1 : 0)
    }

    /// A click on the strip's plan meter, or Cmd+Shift+K: the card where the pane has room
    /// for one, which stays put; else the popover.
    private func togglePlan(cardFits: Bool) {
        PCodePlanCardLayout.toggle(
            pinned: &session.planCardPinned,
            popoverShown: &planPopoverShown,
            cardFits: cardFits)
    }

    /// The plan's checklist in the gutter beside the transcript, dressed as the composer card.
    private func planCard(maxListHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return PCodePlanListPanel(
            items: session.state.plan,
            maxListHeight: maxListHeight,
            onClose: { session.planCardPinned = false })
            .background(
                shape
                    .fill(cardSurfaceColor)
                    .shadow(
                        color: .black.opacity(theme.isDark ? 0.28 : 0.08),
                        radius: theme.isDark ? 12 : 10,
                        x: 0,
                        y: theme.isDark ? 3 : 2))
            .overlay(
                shape
                    .strokeBorder(
                        ghostty.config.foregroundColor.opacity(theme.isDark ? 0.11 : 0.12), lineWidth: 1)
                    .allowsHitTesting(false))
            .contentShape(shape)
    }

    private func consumePendingPopover() {
        guard interactive, let pending = session.pendingPopover else { return }
        session.pendingPopover = nil
        DispatchQueue.main.async {
            switch pending {
            case .model: session.openModelPicker()
            case .effort: effortPopoverShown = true
            case .agents:
                if !session.isConductor { agentsPopoverShown = true }
            case .sandbox: sandboxPopoverShown = true
            case .mcp: mcpPopoverShown = true
            }
        }
    }

    private func composerCard(editorHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return VStack(spacing: 0) {
            Group {
                if interactive {
                    PCodeComposerEditor(
                        editor: session.editor,
                        foreground: theme.foreground,
                        accent: theme.accent,
                        contentHeight: $contentHeight,
                        isFocused: $isFocused)
                        .onAppear {
                            if session.isConductor {
                                session.editor.textView.placeholder = PCodeConductor.composerPlaceholder
                            }
                        }
                } else {
                    let draft = session.textView?.string ?? ""
                    let placeholder = session.isConductor
                        ? PCodeConductor.composerPlaceholder
                        : PCodeComposerEditorView.placeholder
                    Text(draft.isEmpty ? placeholder : draft)
                        .lineLimit(draft.isEmpty ? 1 : nil)
                        .font(Font(PCodeTypography.shared.snapshot.proseNSFont()))
                        .foregroundStyle(
                            draft.isEmpty
                                ? ghostty.config.foregroundColor.opacity(0.38)
                                : ghostty.config.foregroundColor)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.horizontal, PCodeComposerEditorView.horizontalInset + 5)
                        .padding(.vertical, PCodeComposerEditorView.verticalInset)
                }
            }
            .frame(height: editorHeight)
            .background(alignment: .topLeading) {
                if interactive, !session.isConductor {
                    // Floating cards consume clicks on their anchor. Keep it out of the text.
                    Color.clear
                        .frame(width: 1, height: 1)
                        .onAppear { session.filePickerAnchors += 1 }
                        .onDisappear {
                            session.filePickerAnchors -= 1
                            DispatchQueue.main.async {
                                if session.filePickerAnchors == 0 { session.dismissFilePicker() }
                            }
                        }
                        .pickerPopover(session.filePicker, dismiss: { session.dismissFilePicker() }) { picker in
                            PCodeNativePickerView(
                                picker: picker, title: "Insert File", icon: "at", shortcut: PCodeShortcutAction.insertFile.hint,
                                placeholder: "Search files", rowText: PCodeNativePickerView.fileText)
                                .frame(width: 380)
                        }
                }
            }

            composerToolbar
        }
        .background(
            shape
                .fill(cardSurfaceColor)
                .shadow(
                    color: .black.opacity(theme.isDark ? 0.28 : 0.08),
                    radius: theme.isDark ? 12 : 10,
                    x: 0,
                    y: theme.isDark ? 3 : 2))
        .overlay(
            shape
                .strokeBorder(cardBorderColor, lineWidth: 1)
                .allowsHitTesting(false))
        .contentShape(shape)
        .onTapGesture {
            if interactive { session.focus() }
        }
    }

    private var composerToolbar: some View {
        let status = session.composerStatus
        let team = activeTeam
        let modelDisplay = Self.modelPillDisplay(model: activeModel, team: team)
        let effortLabel = PCodeSessionMetadataDisplay.normalizedEffort(activeEffort)
        let contextRatio = PCodeSessionMetadataDisplay.contextFillRatio(activeContext)

        return HStack(spacing: 6) {
            if let modelDisplay {
                let fallbackFrom = activeRateLimitFallbackFrom
                let isRateLimitFallback = !fallbackFrom.isEmpty
                let modelLabel = PCodeComposerModelPillLabel(
                    display: modelDisplay,
                    isRateLimitFallback: isRateLimitFallback,
                    showsChevron: interactive,
                    isDark: theme.isDark
                )

                let modelHelp = Self.modelPillTooltip(
                    model: activeModel,
                    team: team,
                    rateLimitFallbackFrom: fallbackFrom,
                    interactive: interactive
                )

                if interactive {
                    Button { session.openModelPicker() } label: { modelLabel }
                        .modifier(PCodeComposerControl())
                        .accessibilityLabel(team.map { "\($0.lead) → \($0.worker)" } ?? activeModel)
                        .help(modelHelp)
                        .onAppear { session.modelPillAnchors += 1 }
                        .onDisappear {
                            session.modelPillAnchors -= 1
                            // The popover went with its pill (another pane selected, the
                            // model unknown), which SwiftUI doesn't report through the
                            // binding: cancel, so the host isn't left waiting. Deferred,
                            // in case a replacement pill appears in the same update.
                            DispatchQueue.main.async {
                                if session.modelPillAnchors == 0 { session.dismissModelPopover() }
                            }
                        }
                        .pickerPopover(session.modelPopover, dismiss: { session.dismissModelPopover() }) { picker in
                            PCodeNativePickerView(
                                picker: picker, title: "Model", icon: "cpu", shortcut: PCodeShortcutAction.modelPicker.hint,
                                placeholder: "Search, or provider:model-id", showsNote: false,
                                rowText: PCodeNativePickerView.modelText)
                                .frame(width: 300)
                        }
                } else {
                    modelLabel
                        .help(modelHelp)
                }
            }

            if let effortLabel {
                effortButton(effortLabel)
                    .layoutPriority(1)
            }

            if !session.isConductor {
                PCodeComposerAgentsButton(
                    pane: pane,
                    session: session,
                    agentsStore: pane.agentsStore,
                    interactive: interactive,
                    canOpenInspector: canOpenInspector,
                    accent: theme.accent,
                    isDark: theme.isDark,
                    workspace: workspace,
                    popoverShown: $agentsPopoverShown
                )
                .layoutPriority(1)
            }

            if draftMode == .shell {
                modeBadge(icon: "terminal", title: "Shell", tint: .orange)
                    .layoutPriority(1)
            } else if draftMode == .command || draftMode == .unknownCommand {
                PCodeComposerCommandBadge(
                    draft: session.draftCommand, recognized: draftMode == .command,
                    catalog: session.completion.catalog, accent: theme.accent, isDark: theme.isDark)
                    .layoutPriority(draftMode == .command ? 0 : 1)
            }

            Spacer(minLength: 8)

            if !activeContext.isEmpty {
                contextMeter(text: activeContext, ratio: contextRatio)
                    .layoutPriority(1)
            }

            if !session.isConductor {
                sandboxButton
                    .layoutPriority(1)
            } else if interactive, let workspace {
                conductorNewButton(workspace: workspace)
                    .layoutPriority(1)
            }

            sendModeButton(status: status)
                .layoutPriority(1)

            actionButton
                .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(height: Self.toolbarHeight)
        .onChange(of: activeEffort) {
            if PCodeSessionMetadataDisplay.normalizedEffort($0) == nil {
                effortPopoverShown = false
            }
        }
    }

    private func modeBadge(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(tint.opacity(0.95))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(tint.opacity(theme.isDark ? 0.16 : 0.12)))
    }

    private func contextMeter(text: String, ratio: Double?) -> some View {
        let tint: Color = {
            guard let ratio else { return .secondary }
            if ratio >= 0.90 { return .red.opacity(0.9) }
            if ratio >= 0.75 { return .orange.opacity(0.9) }
            return .secondary
        }()
        let barHeight: CGFloat = 2.5
        // The bar hangs under the numbers, as wide as they are, rather than
        // beside them. It is an overlay so the text stays on the toolbar's
        // centre line with the pills around it.
        return Text(PCodeNativeSessionPaneContent.contextLabel(text))
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(tint.opacity(0.85))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .overlay(alignment: .bottom) {
                if let ratio {
                    GeometryReader { proxy in
                        let fillWidth: CGFloat = ratio > 0 ? max(2, proxy.size.width * ratio) : 0
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.10))
                            if fillWidth > 0 {
                                Capsule(style: .continuous)
                                    .fill(tint.opacity(0.85))
                                    .frame(width: fillWidth)
                            }
                        }
                    }
                    .frame(height: barHeight)
                    .offset(y: barHeight + 2)
                }
            }
            .padding(.horizontal, 4)
            .help("Context window usage")
    }

    @ViewBuilder
    private func effortButton(_ effortLabel: String) -> some View {
        let isExplicit = effortLabel.lowercased() != "default"
        let pillTint: Color = isExplicit ? Color(nsColor: theme.accent) : .primary
        let pill = HStack(spacing: 3.5) {
            Image(systemName: "brain")
                .font(.system(size: 10, weight: .medium))
            Text(effortLabel == "persistent" ? "∞" : effortLabel)
                .accessibilityLabel(effortLabel)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isExplicit ? pillTint.opacity(0.92) : .secondary.opacity(0.82))
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .contentShape(Capsule())

        if interactive {
            Button { effortPopoverShown.toggle() } label: { pill }
                .modifier(PCodeComposerControl())
                .help("Thinking effort: \(effortLabel) (" + (PCodeShortcutAction.effortHint.map { "\($0) or " } ?? "") + "/effort)")
                .floatingCard(isPresented: $effortPopoverShown) {
                    PCodeEffortPopover(
                        activeEffort: effortLabel,
                        model: activeModel,
                        reasoningDeadline: session.state.activeReasoningDeadline,
                        onSelect: { level in
                            effortPopoverShown = false
                            if level != effortLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                                session.setEffort(level)
                            }
                            DispatchQueue.main.async { session.focus() }
                        }
                    )
                }
        } else {
            pill
        }
    }

    @ViewBuilder
    private var sandboxButton: some View {
        let sandbox = session.sandboxState
        let iconName = sandbox.locked
            ? "lock.shield.fill"
            : (sandbox.enabled ? "checkmark.shield" : "shield.slash")
        let labelText = sandbox.enabled ? "Sandbox" : "Full access"
        let pillTint: Color = sandbox.enabled ? .green : .primary
        let pill = HStack(spacing: 3.5) {
            Image(systemName: iconName)
                .font(.system(size: 10, weight: .semibold))
            Text(labelText)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(sandbox.enabled ? pillTint.opacity(0.92) : .secondary.opacity(0.85))
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .contentShape(Capsule())

        if interactive {
            Button { sandboxPopoverShown.toggle() } label: { pill }
                .modifier(PCodeComposerControl())
                .help(
                    sandbox.enabled
                        ? "Filesystem & credential sandbox is on for this session (/sandbox)"
                        : "Full local access — click to enable sandbox for this session (/sandbox)")
                .floatingCard(isPresented: $sandboxPopoverShown, alignment: .trailing) {
                    PCodeSandboxPopover(session: session)
                }
        } else {
            pill
        }
    }

    @ViewBuilder
    private func conductorNewButton(workspace: PCodeWorkspace) -> some View {
        let isFailed: Bool = {
            if case .failed = session.connection { return true }
            return false
        }()
        let canReset = (!pane.isBlank || isFailed) && (!session.isBusy || isFailed)
        Button {
            workspace.newConductorConversation()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "eraser")
                    .font(.system(size: 10, weight: .medium))
                Text("Clear")
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(canReset ? Color.secondary : Color.secondary.opacity(0.45))
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(canReset ? 0.055 : 0.03)))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.primary.opacity(canReset ? 0.08 : 0.05), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canReset)
        .help(
            session.isBusy && !isFailed
                ? "Wait for Conductor to finish or press Ctrl+C before clearing the conversation"
                : "Clear the Conductor conversation and start fresh (/new)"
        )
        .accessibilityLabel("Clear Conductor conversation")
    }

    @ViewBuilder
    private func sendModeButton(status: PCodeComposerStatus) -> some View {
        let labelText = status.sendModeOnce ? "\(status.sendMode) (once)" : status.sendMode
        let isInterrupt = status.sendMode == "interrupt"
        let pillTint: Color = isInterrupt
            ? .orange
            : (status.sendModeOnce ? Color(nsColor: theme.accent) : .primary)
        let pill = Text(labelText)
            .font(.system(size: 10.5, weight: labelText == "steering" ? .regular : .medium))
            .foregroundStyle(isInterrupt || status.sendModeOnce ? pillTint.opacity(0.92) : .secondary.opacity(0.78))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(pillTint.opacity(isInterrupt || status.sendModeOnce ? 0.09 : 0)))
            .contentShape(Capsule())

        if interactive {
            Button { session.cycleSendMode() } label: { pill }
                .modifier(PCodeComposerControl())
                .help("Send mode for the next message (Ctrl+S)")
        } else {
            pill
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        if hasDraft {
            Button {
                session.submitCurrentDraft()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color(nsColor: theme.accent)))
            }
            .buttonStyle(.plain)
            .disabled(!interactive)
            .help("Send (Enter)")
        } else if session.isBusy && !session.state.isOnlyEnablingMCPDefaults {
            Button {
                session.cancel()
                session.focus()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.red.opacity(0.9))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.red.opacity(theme.isDark ? 0.18 : 0.12)))
                    .overlay(Circle().strokeBorder(Color.red.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(!interactive)
            .help("Stop (Ctrl+C)")
        } else {
            Image(systemName: "arrow.up")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(Color.primary.opacity(0.28))
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(0.07)))
        }
    }

    private func toastPill(_ toast: String) -> some View {
        Text(toast)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(ghostty.config.foregroundColor.opacity(0.88))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(cardSurfaceColor)
                    .shadow(color: .black.opacity(theme.isDark ? 0.30 : 0.10), radius: 8, y: 2))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(ghostty.config.foregroundColor.opacity(0.12), lineWidth: 1))
    }

    /// Startup and turn-error notices above the composer: approval, trust, host/agent failure, or interrupted/failed turn.
    @ViewBuilder private var cards: some View {
        if let approval = session.pendingApproval {
            PCodeApprovalCard(approval: approval) { session.resolveApproval($0, id: approval.id) }
                .id(approval.id)
        }
        switch session.connection {
        case .needsTrust(let key, let code):
            PCodeComposerNotice(
                title: "Trust this repository?",
                detail: "\(key) ships code that runs at launch with your permissions: \(code.joined(separator: ", ")).",
                isError: false,
                actions: [
                    ("Trust", { session.answerTrust(true) }),
                    ("Not now", { session.answerTrust(false) }),
                ])
        case .failed(let message):
            let dismissAction: [(String, () -> Void)] = (interactive && workspace != nil && !pane.paneErrorDismissed)
                ? [("Dismiss", { workspace?.setErrorAcknowledged(true, row: .pane(pane)) })]
                : []
            PCodeComposerNotice(
                title: "Session host stopped",
                detail: message,
                isError: true,
                actions: [("Reopen", { session.triggerManualReopen() })] + dismissAction)
        default:
            if !session.state.startupError.isEmpty {
                let dismissAction: [(String, () -> Void)] = (interactive && workspace != nil && !pane.paneErrorDismissed)
                    ? [("Dismiss", { workspace?.setErrorAcknowledged(true, row: .pane(pane)) })]
                    : []
                PCodeComposerNotice(
                    title: "Agent startup failed",
                    detail: "\(session.state.startupError)\nChoose another model with /model.",
                    isError: true,
                    actions: dismissAction)
            } else if interactive, let workspace {
                PCodeTurnFailureNotice(workspace: workspace, pane: pane, session: session)
            }
        }
    }
}

/// Shares the activity strip's leading slot with the session title, never a second row.
private struct PCodeDraftProjectControls: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession

    private var checkout: String {
        let branch = pane.sessionContext.branch
        if !branch.isEmpty { return branch }
        return workspace.info(for: pane)?.worktreeName ?? pane.worktreeName ?? ""
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { workspace.openDirectoryPicker() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                    Text(workspace.projectName(for: pane)).fontWeight(.medium)
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(workspace.projectPath(for: pane))\n" + PCodeShortcutAction.openProject.help("Choose project"))
            .layoutPriority(1)
            if session.canChooseWorktree {
                Menu {
                    Picker("Checkout", selection: $session.worktreeChoice) {
                        Text("Project Default").tag(PCodeComposerSession.WorktreeChoice.automatic)
                        Text("New Worktree").tag(PCodeComposerSession.WorktreeChoice.new)
                        Text("Main Checkout").tag(PCodeComposerSession.WorktreeChoice.main)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(choiceLabel, systemImage: "arrow.triangle.branch")
                }
                .menuStyle(.borderlessButton)
                .frame(maxWidth: 200, alignment: .leading)
                .help(checkout.isEmpty ? "Choose where this session will run" : "Last reported branch: \(checkout)")
            } else if !checkout.isEmpty {
                Label(checkout, systemImage: "arrow.triangle.branch")
                    .help(workspace.info(for: pane)?.workspace ?? pane.directory)
            }
        }
        .font(.system(size: 11.5))
        .controlSize(.small)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
    }

    private var choiceLabel: String {
        // The last host's branch can outlive a checkout change while its replacement starts.
        switch session.worktreeChoice {
        case .automatic: return "Project Default"
        case .new: return "New Worktree"
        case .main: return "Main Checkout"
        }
    }
}

/// Copy and command helpers for inline composer notices when a turn fails because
/// provider credentials need reauthentication.
enum PCodeAuthFailurePresentation {
    static func displayName(for provider: String) -> String {
        let base = provider.split(separator: "@", maxSplits: 1).first.map(String.init) ?? provider
        switch base {
        case "google-cloud": return "Google Cloud"
        case "openai-codex": return "OpenAI Codex"
        case "claude": return "Claude Code"
        case "antigravity": return "Antigravity"
        default: return base.isEmpty ? "Provider" : base
        }
    }

    static func title(for provider: String) -> String {
        "\(displayName(for: provider)) sign-in expired"
    }

    static func detail(for provider: String) -> String {
        let base = provider.split(separator: "@", maxSplits: 1).first.map(String.init) ?? provider
        if base == "google-cloud" {
            return "Sign in to refresh Google Cloud credentials and continue automatically, or reauthenticate in a terminal."
        }
        return "Sign in again to refresh \(displayName(for: provider)) credentials and continue from the last checkpoint."
    }

    static func loginCommand(for provider: String) -> String {
        "/login \(provider)"
    }
}

/// Inline notice shown above the composer when a session's last turn failed or was interrupted,
/// letting the user continue from the last checkpoint or dismiss the error state in one click.
private struct PCodeTurnFailureNotice: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession

    var body: some View {
        let resolution = workspace.statusResolution(for: .pane(pane))
        if resolution.activity == .failed {
            let authProvider = session.state.failedAuthProvider
            if !authProvider.isEmpty {
                PCodeComposerNotice(
                    title: PCodeAuthFailurePresentation.title(for: authProvider),
                    detail: PCodeAuthFailurePresentation.detail(for: authProvider),
                    isError: true,
                    actions: [
                        ("Sign in & Continue", {
                            session.sendSessionCommand(
                                PCodeAuthFailurePresentation.loginCommand(for: authProvider))
                        }),
                        ("Continue", { session.sendSessionCommand("/continue") }),
                        ("Dismiss", {
                            workspace.setErrorAcknowledged(true, row: .pane(pane))
                        }),
                    ])
            } else {
                PCodeComposerNotice(
                    title: resolution.failureReason ?? "Last turn failed",
                    detail: "Continue from the last checkpoint, send a new message, or dismiss this alert.",
                    isError: true,
                    actions: [
                        ("Continue", { session.sendSessionCommand("/continue") }),
                        ("Dismiss", { workspace.setErrorAcknowledged(true, row: .pane(pane)) }),
                    ])
            }
        }
    }
}

/// Quiet, frameless live-activity row above the native composer card. Its height is always
/// reserved; it holds turn activity on the left and stable trailing pills (plan progress and
/// MCP status) anchored to the right so spinner and elapsed-clock updates never shift them.
private struct PCodeNativeActivityStrip: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeWorkspace) private var workspace
    let draftProject: PCodeDraftProjectControls?
    let sessionID: String?
    let status: PCodeComposerStatus
    let startedAt: Date?
    var tasks: [PCodePlanItem] = []
    var mcp: PCodeMCPState = PCodeMCPState()
    @Binding var mcpPopoverShown: Bool
    @Binding var planPopoverShown: Bool
    /// The plan's checklist is showing, as the card or the popover.
    var planShown = false
    var interactive: Bool = true
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var btwDrawer: PCodeDrawer
    @ObservedObject var commandsStore: PCodeInspectorCommandsStore
    /// Whether the transcript shows thinking, for the trailing toggle.
    let showsThinking: Bool
    let colorScheme: ColorScheme
    /// Shows or hides the plan's checklist; nil where the strip is only a picture.
    var onTogglePlan: (() -> Void)? = nil
    /// Opens a background job in the Session Inspector's Activity tab.
    var onOpenJobsPill: (() -> Void)? = nil

    private var stripColorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    /// Always offered in interactive panes so `/btw` is discoverable; a static picture
    /// shows it only when there is side activity to report.
    private var showsBtwPill: Bool {
        !session.isConductor
            && (interactive || status.btwRunning > 0 || status.btwReady > 0
                || session.btwThreadCount > 0 || btwDrawer.isOpen)
    }

    private var showsJobsPill: Bool {
        status.jobs > 0 || !commandsStore.postTurnFailedJobIDs.isEmpty
    }

    private var activityBadges: [String] {
        var items: [String] = []
        if status.steeringPending > 0 { items.append("\(status.steeringPending) steering") }
        if status.queued > 0 { items.append("\(status.queued) queued") }
        return items
    }

    var body: some View {
        HStack(spacing: 8) {
            if status.busy || status.starting {
                let colors = PCodeGyroSpinner.paletteColors(for: ghostty.config)
                HStack(spacing: 6) {
                    PCodeStripActivityIndicator(
                        phase: status.phase,
                        primary: colors.primary,
                        secondary: colors.secondary,
                        isLight: stripColorScheme == .light,
                        phaseStabilized: true
                    )
                    if let startedAt {
                        PCodeAppKitElapsedLabel(
                            startedAt: startedAt,
                            minWidth: 0,
                            alignment: .left,
                            isLightOverride: stripColorScheme == .light
                        ) { elapsed in
                            guard elapsed >= 1 else { return nil }
                            return PCodeElapsedLabelStyle(
                                text: PCodeComposerStatus.formatElapsed(elapsed),
                                fontSize: 11,
                                weight: .regular,
                                color: .secondaryLabelColor,
                                alpha: 0.75
                            )
                        }
                        .fixedSize()
                    }
                }
                .layoutPriority(1)
            } else if let draftProject {
                draftProject
            } else if let workspace, let sessionID {
                PCodeSessionIdleLabel(workspace: workspace, sessionID: sessionID,
                                      idle: session.state.stripIdle, frozen: session.hasDraft)
            } else {
                // Idle, the row says what the session is, or what a new one can do.
                PCodeStripIdleLabel(idle: session.state.stripIdle, frozen: session.hasDraft)
            }

            if status.busy, let first = session.workerActivity.first {
                let workers = session.workerActivity
                let summary = PCodeWorkerActivity.label(workers, lead: session.state.model)
                let palette = PCodeAgentModelPresentation.parse(first.identity.model)?.palette
                Text(summary)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette?.tint(isDark: stripColorScheme == .dark) ?? Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(workers.map { $0.identity.help }.joined(separator: "\n\n"))
                    .accessibilityLabel("Delegating: \(summary)")
            }

            if !status.cacheNote.isEmpty {
                Text(status.cacheNote)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if !activityBadges.isEmpty || showsJobsPill || !tasks.isEmpty || mcp.shouldShowIndicator {
                HStack(spacing: 6) {
                    ForEach(Array(activityBadges.enumerated()), id: \.offset) { _, badge in
                        Text(badge)
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
                    }

                    if showsJobsPill {
                        PCodeJobsStripPill(
                            runningCount: status.jobs,
                            failedCount: commandsStore.postTurnFailedJobIDs.count
                        ) {
                            onOpenJobsPill?()
                        }
                        .allowsHitTesting(interactive && onOpenJobsPill != nil)
                    }

                    if !tasks.isEmpty {
                        PCodeTaskStripSummary(items: tasks, isOpen: planShown, onToggle: onTogglePlan)
                            .allowsHitTesting(onTogglePlan != nil)
                            .floatingCard(isPresented: $planPopoverShown, alignment: .trailing) {
                                PCodePlanPopover(
                                    session: session,
                                    onClose: { planPopoverShown = false })
                            }
                    }

                    if mcp.shouldShowIndicator {
                        PCodeMCPStripPill(
                            mcp: mcp,
                            interactive: interactive,
                            popoverShown: $mcpPopoverShown,
                            session: session,
                            colorScheme: colorScheme)
                            .layoutPriority(0.8)
                    }
                }
                .layoutPriority(0.5)
            }

            // Left of Thinking so its changing width grows into free space instead of
            // shifting the Thinking toggle pinned at the trailing edge.
            if showsBtwPill {
                PCodeBtwStripPill(
                    running: status.btwRunning,
                    ready: status.btwReady,
                    threadCount: session.btwThreadCount,
                    isOpen: btwDrawer.isOpen
                ) {
                    session.toggleBtw()
                }
                .allowsHitTesting(interactive)
                .layoutPriority(0.85)
            }

            if interactive {
                PCodeThinkingToggle(shown: showsThinking) { session.toggleThinking() }
                    .layoutPriority(0.9)
            }
        }
        .frame(height: PCodeDock.statusStripHeight)
        .environment(\.colorScheme, stripColorScheme)
    }
}

/// Attention can clear without a host update. Observe the workspace only in the idle label.
private struct PCodeSessionIdleLabel: View {
    @ObservedObject var workspace: PCodeWorkspace
    let sessionID: String
    let idle: PCodeStripIdle
    let frozen: Bool

    var body: some View {
        PCodeStripIdleLabel(idle: idle, frozen: frozen, attention: workspace.attention(for: sessionID))
    }
}

/// The activity strip's left side while no turn runs: the last turn's outcome and the
/// session's name, or a new session's capability tips, one at a time.
struct PCodeStripIdleLabel: View {
    let idle: PCodeStripIdle
    /// Unsent text holds the tip still, so it never changes under someone typing.
    let frozen: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Which tip shows; starts anywhere so sessions don't all open on the same one.
    @State private var step = Int.random(in: 0..<1024)

    static let tipInterval: Duration = .seconds(10)

    static func tipText(_ tip: String) -> AttributedString {
        var text = AttributedString()
        for part in PCodeStripIdle.tipParts(tip) {
            var piece = AttributedString(part.text)
            if part.isCode {
                piece.font = .system(size: 10.5, weight: .medium, design: .monospaced)
                piece.foregroundColor = .primary.opacity(0.72)
            }
            text += piece
        }
        return text
    }

    var attention: PCodeSessionAttention? = nil

    var badge: (symbol: String, tint: Color, label: String)? {
        if let attention, attention.isActionable {
            return (attention.symbolName, attention.tintColor, attention.label)
        }
        guard case .title(let outcome?, _) = idle else { return nil }
        return (outcome.symbol, Self.tint(outcome), outcome.label)
    }

    private var name: String {
        if case .title(_, let name) = idle { return name }
        return ""
    }

    var accessibilityText: String {
        [badge?.label, name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        if badge != nil || !name.isEmpty {
            HStack(spacing: 5) {
                if let badge {
                    Image(systemName: badge.symbol)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(badge.tint)
                }
                Text(name.isEmpty ? (badge?.label ?? "") : name)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
        } else if case .tips(let tips) = idle {
            let tip = tips.isEmpty ? "" : tips[step % tips.count]
            HStack(spacing: 5) {
                Image(systemName: "sparkle")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                ZStack(alignment: .leading) {
                    Text(Self.tipText(tip))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .id(tip)
                        .transition(.opacity)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Tip: " + tip.replacingOccurrences(of: "`", with: ""))
            .task(id: frozen) {
                guard !frozen else { return }
                while true {
                    try? await Task.sleep(for: Self.tipInterval)
                    if Task.isCancelled { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) { step += 1 }
                }
            }
        }
    }

    private static func tint(_ outcome: PCodeStripIdle.Outcome) -> Color {
        switch outcome {
        case .done: return .green.opacity(0.8)
        case .cancelled, .interrupted: return .secondary.opacity(0.8)
        case .failed: return .red.opacity(0.85)
        }
    }
}

/// Jobs pill on the activity strip: shows running background jobs, and surfaces any
/// background job that exited non-zero or failed after the turn ended.
struct PCodeJobsStripPill: View {
    let runningCount: Int
    let failedCount: Int
    let action: () -> Void

    @State private var hovered = false

    static func label(runningCount: Int, failedCount: Int) -> String {
        if runningCount > 0 && failedCount > 0 {
            let jobs = runningCount == 1 ? "job" : "jobs"
            return "\(runningCount) \(jobs) · \(failedCount) failed"
        }
        if failedCount > 0 {
            let jobs = failedCount == 1 ? "job" : "jobs"
            return "\(failedCount) \(jobs) failed"
        }
        let jobs = runningCount == 1 ? "job" : "jobs"
        return "\(runningCount) \(jobs)"
    }

    var body: some View {
        let isError = failedCount > 0
        Button(action: action) {
            HStack(spacing: 3.5) {
                if isError {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(Self.label(runningCount: runningCount, failedCount: failedCount))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isError ? Color.red.opacity(0.92) : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(isError
                        ? Color.red.opacity(hovered ? 0.20 : 0.13)
                        : Color.primary.opacity(hovered ? 0.10 : 0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(isError ? "Show failed background job in Activity" : "Show background jobs in Activity")
    }
}

/// Show/hide thinking pill on the trailing edge of the status strip above the composer.
private struct PCodeThinkingToggle: View {
    let shown: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: shown ? "eye" : "eye.slash")
                    .font(.system(size: 9.5, weight: .semibold))
                Text("Thinking")
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.secondary.opacity(shown ? 0.85 : 0.62))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.08 : 0)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(shown ? "Hide thinking (/show-thinking)" : "Show thinking (/show-thinking)")
        .accessibilityLabel(shown ? "Hide thinking" : "Show thinking")
    }
}

/// Compact MCP indicator pill anchored on the trailing edge of the status strip above the
/// composer. Shows live server count or connecting/alert state without printing into the
/// transcript, and opens `PCodeMCPPopover` on click.
private struct PCodeMCPStripPill: View {
    let mcp: PCodeMCPState
    let interactive: Bool
    @Binding var popoverShown: Bool
    let session: PCodeComposerSession
    let colorScheme: ColorScheme

    @State private var hovered = false

    private var accentTint: Color? {
        switch mcp.tone {
        case .error: return .red
        case .warning: return .orange
        case .inactive, .connecting, .active: return nil
        }
    }

    private var fillColor: Color {
        if let accentTint {
            return accentTint.opacity(hovered ? 0.18 : 0.12)
        }
        return Color.primary.opacity(hovered ? 0.08 : 0)
    }

    private var textColor: Color {
        if let accentTint { return accentTint.opacity(0.95) }
        return mcp.tone == .inactive ? .secondary.opacity(0.82) : .secondary
    }

    @ViewBuilder
    private var indicatorDot: some View {
        if mcp.busy {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.55)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
        } else {
            switch mcp.tone {
            case .active:
                Circle()
                    .fill(Color.green.opacity(0.85))
                    .frame(width: 5.5, height: 5.5)
            case .warning:
                Circle()
                    .fill(Color.orange.opacity(0.92))
                    .frame(width: 5.5, height: 5.5)
            case .error:
                Circle()
                    .fill(Color.red.opacity(0.9))
                    .frame(width: 5.5, height: 5.5)
            case .connecting:
                Circle()
                    .fill(Color.accentColor.opacity(0.85))
                    .frame(width: 5.5, height: 5.5)
            case .inactive:
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.55), lineWidth: 1)
                    .frame(width: 5.5, height: 5.5)
            }
        }
    }

    private var pillLabel: some View {
        HStack(spacing: 5) {
            indicatorDot
            Text(mcp.pillLabel)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 1.5)
        .background(Capsule(style: .continuous).fill(fillColor))
        .overlay(
            Capsule(style: .continuous)
                .stroke(accentTint?.opacity(0.32) ?? .clear, lineWidth: 0.5))
        .contentShape(Capsule())
    }

    var body: some View {
        if interactive {
            Button { popoverShown.toggle() } label: { pillLabel }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help(mcp.tooltipText)
                .accessibilityLabel(mcp.accessibilityLabel)
                .accessibilityHint("Shows MCP servers and per-session controls")
                .floatingCard(isPresented: $popoverShown) {
                    PCodeMCPPopover(session: session)
                }
        } else {
            pillLabel
                .help(mcp.tooltipText)
                .accessibilityLabel(mcp.accessibilityLabel)
        }
    }
}

/// Popover anchored to the status strip's plan meter: the checklist, in a pane too narrow
/// for the plan card. It observes the session so the steps keep up while it is open.
private struct PCodePlanPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    let onClose: () -> Void

    var body: some View {
        PCodePlanListPanel(
            items: session.state.plan,
            maxListHeight: 11 * PCodePlanProgress.sectionRowHeight)
            .frame(width: PCodePlanCardLayout.popoverWidth)
            .padding(.vertical, 2)
            .background {
                Button("") { onClose() }
                    .pcodeShortcut(.togglePlan, store: shortcuts)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

/// Popover anchored to the status strip's MCP pill: live per-session server toggles,
/// sign-in/error actions, default-on preferences, and quick access to `mcp.json`.
private struct PCodeMCPPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var mcp: PCodeMCPState { session.mcpState }
    private var isConnected: Bool { session.connection == .attached }
    private var canControlSession: Bool { isConnected && mcp.available && !mcp.busy }

    private var headerIconColor: Color {
        switch mcp.tone {
        case .active: return .green
        case .warning: return .orange
        case .error: return .red
        case .connecting: return .accentColor
        case .inactive: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PCodeCardHeader(icon: "puzzlepiece.extension", iconColor: headerIconColor, title: "MCP Servers") {
                if mcp.busy {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                        if !mcp.enablingDefaults {
                            Button("Cancel") { session.cancelMCP() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(!isConnected)
                        }
                    }
                } else {
                    PCodeCardBadge(
                        text: mcp.enabledCount > 0 ? "\(mcp.enabledCount) active" : "None active",
                        tint: mcp.enabledCount > 0 ? .green : nil)
                }
            }

            if !mcp.configError.isEmpty {
                Text(mcp.configError)
                    .cardFont(.body)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if mcp.busy, !mcp.status.isEmpty {
                Text(mcp.status)
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !mcp.servers.isEmpty {
                PCodeCardDivider()

                Group {
                    if mcp.servers.count > 6 {
                        ScrollView {
                            serverList
                        }
                        .frame(maxHeight: 260)
                    } else {
                        serverList
                    }
                }
            }

            PCodeCardDivider()

            HStack(spacing: 8) {
                if mcp.locked {
                    Text("MCP disabled by remote profile")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                } else if !mcp.available {
                    Text("Requires a live model")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                } else if !isConnected {
                    Text("Reconnecting to session…")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                } else if mcp.hasOffConfiguredServers {
                    Button("Enable All") { session.enableAllMCP() }
                        .buttonStyle(.plain)
                        .cardFont(.body, weight: .medium)
                        .foregroundStyle(cardStyle?.palette.accent.color ?? Color.accentColor)
                        .disabled(mcp.busy)
                } else if session.composerStatus.busy {
                    Text("Changes apply on next model request")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !mcp.configPath.isEmpty {
                    Button("Open mcp.json") { openConfig(mcp.configPath) }
                        .buttonStyle(.plain)
                        .cardFont(.body)
                        .foregroundStyle(.secondary)
                        .help(mcp.configPath)
                }
            }
        }
        .padding(12)
        .frame(width: 330)
    }

    private var serverList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(mcp.servers) { server in
                serverRow(server)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func serverRow(_ server: PCodeMCPServerState) -> some View {
        HStack(alignment: .top, spacing: 8) {
            serverDot(server)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(server.name)
                        .cardFont(.body, weight: .medium)
                        .foregroundStyle(server.enabled || server.hasIssue ? .primary : .secondary)
                        .lineLimit(1)
                    if server.defaultOn {
                        Text(server.defaultSource == "profile" ? "profile default" : "default")
                            .cardFont(.caption, weight: .medium)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Capsule(style: .continuous).fill(.primary.opacity(0.08)))
                    }
                    if server.oauth {
                        Text("OAuth")
                            .cardFont(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                if server.hasError {
                    Text(server.error)
                        .cardFont(.detail)
                        .foregroundStyle(server.enabled ? Color.orange : Color.red)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(server.error)
                } else if server.needsSignIn {
                    Text("Needs browser sign-in")
                        .cardFont(.detail)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if !server.subtitle.isEmpty {
                    Text(server.subtitle)
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                if server.enabling {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 28, height: 18)
                } else if server.needsSignIn {
                    Button("Sign In") {
                        session.setMCPEnabled(server.name, enabled: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!canControlSession)
                } else if !server.enabled && server.hasError {
                    Button("Retry") {
                        session.setMCPEnabled(server.name, enabled: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!canControlSession)
                } else {
                    Toggle("", isOn: Binding(
                        get: { server.enabled },
                        set: { session.setMCPEnabled(server.name, enabled: $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(!canControlSession)
                }

                let canToggleDefault = server.configured && mcp.canEditDefaults
                let canRetryConnection = server.configured && server.enabled && server.hasError
                let canLogout = server.oauth && mcp.canEditDefaults
                if canToggleDefault || canRetryConnection || canLogout {
                    Menu {
                        if canToggleDefault {
                            Button {
                                session.setMCPDefault(server.name, enabled: !server.defaultOn)
                            } label: {
                                Label(
                                    server.defaultOn ? "Don't start by default" : "Start on by default",
                                    systemImage: server.defaultOn ? "checkmark.circle.fill" : "circle")
                            }
                            .disabled(!isConnected)
                        }
                        if canRetryConnection {
                            Button("Retry connection") {
                                session.setMCPEnabled(server.name, enabled: true)
                            }
                            .disabled(!canControlSession)
                        }
                        if canLogout {
                            if canToggleDefault || canRetryConnection {
                                Divider()
                            }
                            Button("Sign Out & Disable", role: .destructive) {
                                session.logoutMCP(server.name)
                            }
                            .disabled(!canControlSession)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .cardFont(.detail, weight: .medium)
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Server options")
                }
            }
        }
    }

    @ViewBuilder
    private func serverDot(_ server: PCodeMCPServerState) -> some View {
        if server.enabling {
            Circle()
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: 6, height: 6)
        } else if server.enabled {
            Circle()
                .fill(server.hasError ? Color.orange.opacity(0.92) : Color.green.opacity(0.85))
                .frame(width: 6, height: 6)
        } else if server.hasError {
            Circle()
                .fill(Color.red.opacity(0.9))
                .frame(width: 6, height: 6)
        } else if server.needsSignIn {
            Circle()
                .fill(Color.orange.opacity(0.92))
                .frame(width: 6, height: 6)
        } else {
            Circle()
                .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1)
                .frame(width: 6, height: 6)
        }
    }

    private func openConfig(_ rawPath: String) {
        let url = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}

/// A native composer's completion menu, hung above the input card from where the
/// completed word starts, in the same rows as the terminal editor's (`PCodeCompletionList`).
/// Shared by the main composer and the `/btw` side chat's mini-composer.
struct PCodeComposerCompletionLayer: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var completion: PCodeComposerCompletion
    let maxWidth: CGFloat
    let anchorX: () -> CGFloat?
    let onAccept: (Int) -> Void
    @ObservedObject private var typography = PCodeTypography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: .topLeading) {
                if completion.isOpen {
                    // Read so a typography change redraws; fonts and colors are cached.
                    let _ = typography.snapshot
                    let style = PCodeCardStyle.current(ghostty.config)
                    let rowHeight = Self.rowHeight(style.fonts)
                    let size = Self.size(completion.rows, fonts: style.fonts, rowHeight: rowHeight)
                    let width = maxWidth > 0 ? min(size.width, maxWidth) : size.width
                    let boxSize = CGSize(width: width, height: size.height)
                    // The card's text starts at its own inset; the list's text lines up with the word.
                    let rawX = (anchorX() ?? 0)
                        - PCodeCompletionLayer.textInset - PCodeCompletionLayer.listPadding
                    let x = min(max(0, rawX), max(0, maxWidth - width))
                    PCodeCompletionList(
                        rows: completion.rows.map { ($0.display, $0.meta) },
                        selected: completion.selected,
                        revision: completion.revision,
                        rowHeight: rowHeight,
                        textWidth: PCodeCompletionLayer.textWidth(completion.rows.map(\.display), fonts: style.fonts),
                        onAccept: onAccept)
                        .frame(width: boxSize.width, height: boxSize.height)
                        .pcodeCardSurface(style)
                        // Not alignment guides: SwiftUI drops them on content inside
                        // an `if`, which hung the list down from the card's top-left.
                        .offset(x: x, y: -boxSize.height - PCodeCompletionLayer.margin)
                        .animation(PCodeCompletionLayer.resizeAnimation(reduceMotion: reduceMotion), value: boxSize)
                        .animation(PCodeCompletionLayer.resizeAnimation(reduceMotion: reduceMotion), value: x)
                        .transition(PCodeCompletionPopupTransition(
                            anchor: PCodeCompletionLayer.anchor(
                                CGPoint(x: x, y: -PCodeCompletionLayer.margin), in: boxSize),
                            upward: true,
                            reduceMotion: reduceMotion))
                }
            }
            .animation(
                PCodeCompletionLayer.visibilityAnimation(isOpen: completion.isOpen, reduceMotion: reduceMotion),
                value: completion.isOpen)
    }

    /// One dense row: a line of the card's body font and a little air.
    static func rowHeight(_ fonts: PCodeCardFonts) -> CGFloat {
        fonts.bodyLineHeight + 2 * PCodeCompletionLayer.rowPadding
    }

    /// As `PCodeCompletionLayer.frame`'s width and height, for rows of plain text.
    static func size(_ rows: [PCodeComposerCompletion.Row], fonts: PCodeCardFonts, rowHeight: CGFloat) -> CGSize {
        let width = PCodeCompletionLayer.width(texts: rows.map(\.display), metas: rows.map(\.meta), fonts: fonts)
        let height = CGFloat(min(rows.count, PCodeCompletionLayer.maxRows)) * rowHeight + 2 * PCodeCompletionLayer.listPadding
        return CGSize(width: width, height: height)
    }
}

/// A card above the composer for a startup state, with optional buttons.
private struct PCodeComposerNotice: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let title: String
    let detail: String
    let isError: Bool
    let actions: [(String, () -> Void)]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(isError ? Color.red : Color.orange)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ghostty.config.foregroundColor.opacity(0.9))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(ghostty.config.foregroundColor.opacity(0.65))
                    .lineLimit(8)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(action.0, action: action.1)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(ghostty.config.backgroundColor)
                .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isError ? Color.red.opacity(0.45) : ghostty.config.splitDividerColor, lineWidth: 1))
    }
}

/// Inline approval card above the composer with a scrollable, non-truncated command view.
private struct PCodeApprovalCard: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let approval: PCodePendingApproval
    let choose: (PCodePendingApproval.Choice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(approval.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ghostty.config.foregroundColor.opacity(0.92))
                Spacer(minLength: 8)
                if approval.mcpServer != nil {
                    Button("Cancel") { choose(.cancel) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button(approval.denyLabel) { choose(.decline) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(approval.allowLabel) { choose(.accept) }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
            }

            if !approval.message.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let server = approval.mcpServer {
                            Text(verbatim: "Server: \(server)").bold()
                            Divider()
                        }
                        Text(verbatim: approval.message)
                    }
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(ghostty.config.foregroundColor.opacity(0.9))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.06)))
            }

            if !approval.detail.isEmpty {
                Text(approval.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(ghostty.config.foregroundColor.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(ghostty.config.backgroundColor)
                .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
    }
}

/// Popover anchored to the composer toolbar's sandbox pill.
private struct PCodeSandboxPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @State private var grantPath = ""
    @State private var grantScope: PCodeSandboxGrantScope = .session
    @State private var cachedSuggestions: [String] = []
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var sandbox: PCodeSandboxState { session.sandboxState }

    private var backendBadge: String? {
        guard sandbox.enabled else { return nil }
        if sandbox.locked { return "Locked" }
        if !sandbox.shellSandbox { return "Files only" }
        switch sandbox.backend {
        case "seatbelt": return "Seatbelt"
        case "bwrap": return "bwrap"
        case "": return nil
        default: return sandbox.backend
        }
    }

    private func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func refreshSuggestions(for raw: String) {
        let noNewlines = raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard let firstNonSpace = noNewlines.firstIndex(where: { !$0.isWhitespace }) else {
            cachedSuggestions = []
            return
        }
        // Preserve trailing spaces so directories with spaces complete accurately.
        let cleaned = String(noNewlines[firstNonSpace...])
        let preserveTilde = cleaned.hasPrefix("~")
        let query: String
        if PCodePathCompleter.isPathQuery(cleaned) {
            query = cleaned
        } else {
            let base = session.state.workspace.isEmpty ? session.directory : session.state.workspace
            let prefix = base.hasSuffix("/") ? base : base + "/"
            query = prefix + cleaned
        }
        let matches = PCodePathCompleter.directorySuggestions(for: query, limit: 6)
        cachedSuggestions = matches.map {
            PCodePathCompleter.formatPath($0, preserveTilde: preserveTilde)
        }
    }

    private func grantBadge(
        for root: String,
        sessionGrants: Set<String>,
        projectGrants: Set<String>,
        globalGrants: Set<String>
    ) -> (label: String, color: Color)? {
        if sessionGrants.contains(root) { return ("session", .green) }
        if projectGrants.contains(root) { return ("project", .blue) }
        if globalGrants.contains(root) { return ("global", .purple) }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PCodeCardHeader(
                icon: sandbox.locked
                    ? "lock.shield.fill"
                    : (sandbox.enabled ? "checkmark.shield.fill" : "shield.slash"),
                iconColor: sandbox.enabled ? .green : nil,
                title: sandbox.enabled ? "Sandbox Active" : "Full Access"
            ) {
                if let badge = backendBadge {
                    PCodeCardBadge(text: badge)
                }
            }

            Text(
                sandbox.enabled
                    ? "Writes limited to workspace, caches & temp; credential files unreadable; network open."
                    : "File tools and shell commands run without filesystem restrictions."
            )
            .cardFont(.body)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if !sandbox.configError.isEmpty {
                Text("Policy error: \(sandbox.configError)")
                    .cardFont(.body)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            PCodeCardDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Sandbox this session")
                            .cardFont(.body, weight: .medium)
                        if sandbox.locked {
                            Text("Locked on by remote profile")
                                .cardFont(.detail)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { sandbox.enabled },
                        set: { session.setSandboxEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(sandbox.locked)
                    .accessibilityLabel("Sandbox this session")
                }

                HStack(alignment: .center, spacing: 8) {
                    Text("Default for new sessions")
                        .cardFont(.body)
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { sandbox.defaultEnabled },
                        set: { session.setSandboxDefault($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("Default for new sessions")
                }
            }

            if sandbox.enabled {
                PCodeCardDivider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Writable roots")
                        .cardFont(.detail, weight: .semibold)
                        .foregroundStyle(.secondary)

                    if !sandbox.writable.isEmpty {
                        let sGrants = Set(sandbox.sessionGrants)
                        let pGrants = Set(sandbox.projectGrants)
                        let gGrants = Set(sandbox.globalGrants)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(sandbox.writable, id: \.self) { root in
                                    HStack(spacing: 4) {
                                        Text(displayPath(root))
                                            .cardFont(.mono)
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if let badge = grantBadge(
                                            for: root,
                                            sessionGrants: sGrants,
                                            projectGrants: pGrants,
                                            globalGrants: gGrants
                                        ) {
                                            Text(badge.label)
                                                .cardFont(.caption, weight: .medium)
                                                .foregroundStyle(badge.color)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(
                                                    Capsule(style: .continuous)
                                                        .fill(badge.color.opacity(0.14)))
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 96)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                                .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
                    }

                    Picker("", selection: $grantScope) {
                        ForEach(PCodeSandboxGrantScope.allCases) { scope in
                            Text(scope.label).tag(scope)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)

                    HStack(spacing: 6) {
                        TextField("Allow path (~/… or /…)", text: $grantPath)
                            .textFieldStyle(.roundedBorder)
                            .cardFont(.body)
                            .onSubmit(submitGrant)
                            .onChange(of: grantPath) { newValue in
                                refreshSuggestions(for: newValue)
                            }
                        Button("Allow", action: submitGrant)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(grantPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !cachedSuggestions.isEmpty {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(cachedSuggestions, id: \.self) { suggestion in
                                Button {
                                    grantPath = suggestion.hasSuffix("/") ? suggestion : suggestion + "/"
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "folder")
                                            .cardFont(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(suggestion)
                                            .cardFont(.mono)
                                            .foregroundStyle(.primary.opacity(0.9))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(
                            RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                                .fill(.primary.opacity(0.06)))
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func submitGrant() {
        let trimmed = grantPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.allowSandboxWrite(trimmed, scope: grantScope)
        grantPath = ""
    }
}

/// Popover anchored to the composer toolbar's (or `/btw` side chat's) thinking effort pill.
struct PCodeEffortPopover: View {
    let activeEffort: String
    /// Only the main session can opt in to persistent reasoning, not a `/btw` target.
    var model: String = ""
    var reasoningDeadline: Date?
    /// The keys that step the effort, shown in the heading when it has them.
    var shortcut: String? = PCodeShortcutAction.effortHint
    let onSelect: (String) -> Void

    @State private var focused: Int?
    @Namespace private var highlightNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let standardOptions: [(id: String, title: String, subtitle: String)] = [
        ("default", "Default", "Model's provider default"),
        ("low", "Low", "Fastest, minimal thinking"),
        ("medium", "Medium", "Balanced speed and depth"),
        ("high", "High", "Deeper reasoning"),
        ("xhigh", "XHigh", "Maximum reasoning effort"),
    ]

    var options: [(id: String, title: String, subtitle: String)] {
        guard PCodeSessionSeed.supportsPersistentEffort(model: model) else { return Self.standardOptions }
        return Self.standardOptions + [("persistent", "∞ Persistent", "Extended reasoning for this session only")]
    }

    private var normalizedActive: String {
        activeEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PCodeCardHeader(icon: "brain", title: "Thinking Effort", shortcut: shortcut)
            if let reasoningDeadline {
                Text("Reasoning deadline: \(reasoningDeadline.formatted(date: .abbreviated, time: .shortened))")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
            }
            PCodeCardDivider()
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    Button {
                        onSelect(option.id)
                    } label: {
                        PCodeCardRow(
                            highlighted: focused == index,
                            current: normalizedActive == option.id,
                            showsCheck: true,
                            namespace: highlightNamespace
                        ) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.title)
                                    .cardFont(.body, weight: .medium)
                                Text(option.subtitle)
                                    .cardFont(.detail)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { focused = index } else if focused == index { focused = nil }
                    }
                    .accessibilityLabel("\(option.title), \(option.subtitle)")
                    .accessibilityAddTraits(normalizedActive == option.id ? .isSelected : [])
                }
            }
            .animation(PCodeMotion.selectionGlide(reduceMotion: reduceMotion), value: focused)
        }
        .padding(PCodeFloatingCard.padding)
        .frame(width: 250)
        .cardMenuKeyboard(
            count: options.count,
            focused: $focused,
            start: options.firstIndex { $0.id == normalizedActive },
            onAccept: { onSelect(options[$0].id) })
    }
}

/// Scoped Agents toolbar button that observes `agentsStore` directly so live worker
/// state updates only redraw this pill instead of the entire composer pane.
private struct PCodeComposerAgentsButton: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    let interactive: Bool
    let canOpenInspector: Bool
    let accent: NSColor
    let isDark: Bool
    let workspace: PCodeWorkspace?
    @Binding var popoverShown: Bool

    @State private var policy = PCodeSessionAgentPolicySnapshot.default

    private var activeSessionID: String? {
        if !session.state.sessionID.isEmpty { return session.state.sessionID }
        if let sid = pane.sessionID, !sid.isEmpty { return sid }
        return session.resumeSessionID
    }

    private var savedSessionDirectory: URL? {
        if session.connection == .attached && !session.state.saving { return nil }
        return PCodeSavedSessionDirectory.resolve(
            reportedDirectory: session.state.sessionDirectory,
            sessionID: activeSessionID
        )
    }

    private var activeCount: Int {
        max(session.activeAgentCount, agentsStore.activeCount)
    }

    private var waitingCount: Int {
        agentsStore.agents.reduce(0) { $0 + (PCodeSessionAgents.isWaiting($1) ? 1 : 0) }
    }

    var body: some View {
        let display = PCodeSessionAgentsPillDisplay.make(
            policy: policy,
            activeCount: activeCount,
            waitingCount: waitingCount,
            interactive: interactive
        )
        let pill = PCodeSessionAgentsPillLabel(
            display: display,
            accent: accent,
            isDark: isDark
        )

        Group {
            if interactive {
                Button {
                    if !popoverShown {
                        pane.flushDeferredInspectorEvents()
                        refreshPolicy()
                    }
                    popoverShown.toggle()
                } label: {
                    pill
                }
                .modifier(PCodeComposerControl())
                .help(display.tooltip)
                .accessibilityLabel(display.accessibilityLabel)
                .floatingCard(isPresented: $popoverShown) {
                    PCodeSessionAgentsPopover(
                        session: session,
                        agentsStore: agentsStore,
                        savedSessionDirectory: savedSessionDirectory,
                        activeSessionID: activeSessionID,
                        policy: policy,
                        canOpenInspector: canOpenInspector,
                        onPolicyDidChange: {
                            refreshPolicy()
                        },
                        onInspectAgent: { callID in
                            popoverShown = false
                            workspace?.dismissDockedConductorIfNeeded()
                            pane.flushDeferredInspectorEvents()
                            if callID == nil {
                                pane.inspectorState.activityFilter = .agents
                            }
                            pane.inspectorState.openAgent(callID: callID)
                        },
                        onPrefillComposer: { text in
                            popoverShown = false
                            session.insert(text)
                        },
                        onOpenSettings: {
                            popoverShown = false
                            PCodeSettingsController.shared.show(tab: PCodeAgentsSettingsPane.tab)
                        }
                    )
                }
            } else {
                pill
                    .help(display.tooltip)
                    .accessibilityLabel(display.accessibilityLabel)
            }
        }
        .onAppear {
            refreshPolicy()
        }
        .onChange(of: savedSessionDirectory) { _, _ in
            refreshPolicy()
        }
        .onChange(of: session.agentsPolicyRefreshToken) { _, _ in
            refreshPolicy()
        }
        .onChange(of: popoverShown) { _, shown in
            if shown { pane.flushDeferredInspectorEvents() }
            refreshPolicy()
        }
        .onChange(of: session.activeAgentCount) { _, _ in
            if popoverShown { pane.flushDeferredInspectorEvents() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshPolicy()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: PCodeAgentSettings.didChange)
                .receive(on: RunLoop.main)
        ) { notification in
            if PCodeSessionAgents.didChangeAffects(notification: notification, sessionDirectory: savedSessionDirectory) {
                refreshPolicy()
            }
        }
    }

    private func refreshPolicy() {
        policy = PCodeSessionAgents.loadPolicy(sessionDirectory: savedSessionDirectory)
    }
}

/// Which control the user clicked on a closed/dormant session's Peek composer tray,
/// so waking the session immediately focuses or opens that exact control.
enum PCodePeekWakeAction: Equatable {
    case focusEditor
    case openModelPicker
    case openEffortPopover
    case openAgentsPopover
    case openSandboxPopover
    case openMCPPopover
    case cycleSendMode
}

/// Disk-seeded composer tray rendered at the bottom of a closed/dormant session's Peek card.
/// Matches `PCodeNativeSessionPaneContent`'s layout and pills without spawning a `pcode` host;
/// clicking the editor or any toolbar pill wakes the session in place and forwards the action.
struct PCodeClosedSessionComposerTray: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let seed: PCodeSessionSeed
    var sessionID: String? = nil
    /// The session's name, shown on the strip's left as the open editor does when idle.
    let title: String
    let plan: [PCodePlanItem]
    let showsThinking: Bool
    let onToggleThinking: () -> Void
    let onWake: (PCodePeekWakeAction) -> Void
    @ObservedObject private var typography = PCodeTypography.shared
    @State private var agentsPolicy = PCodeSessionAgentPolicySnapshot.default

    private static let cornerRadius: CGFloat = PCodeNativeSessionPaneContent.cornerRadius
    private static let toolbarHeight: CGFloat = 38
    private static let editorHeight: CGFloat = 44

    private var theme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: NSColor(ghostty.config.backgroundColor),
            foreground: NSColor(ghostty.config.foregroundColor))
    }

    private var colorScheme: ColorScheme {
        theme.isDark ? .dark : .light
    }

    private var cardSurfaceColor: Color {
        let base = NSColor(ghostty.config.backgroundColor)
        let lifted = theme.isDark
            ? base.blended(withFraction: 0.065, of: .white)
            : base.blended(withFraction: 0.035, of: theme.foreground)
        return Color(nsColor: lifted ?? theme.promptBackground)
    }

    private var cardBorderColor: Color {
        ghostty.config.foregroundColor.opacity(theme.isDark ? 0.10 : 0.11)
    }

    var body: some View {
        let modelDisplay = PCodeNativeSessionPaneContent.modelPillDisplay(model: seed.model, team: seed.team)
        let effortLabel = PCodeSessionMetadataDisplay.normalizedEffort(seed.effort)
        let contextRatio = PCodeSessionMetadataDisplay.contextFillRatio(seed.context)
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)

        VStack(spacing: 6) {
            // Activity strip matching `PCodeNativeActivityStrip`.
            HStack(spacing: 8) {
                PCodeStripIdleLabel(
                    idle: title.isEmpty ? .empty : .title(outcome: nil, name: title),
                    frozen: true)
                Spacer(minLength: 8)
                if !plan.isEmpty {
                    PCodeTaskStripSummary(items: plan)
                        .allowsHitTesting(false)
                }
                if let mcp = seed.mcp, mcp.shouldShowIndicator {
                    Button { onWake(.openMCPPopover) } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(mcp.enabledCount > 0 ? Color.green.opacity(0.85) : Color.clear)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            mcp.enabledCount > 0 ? Color.clear : Color.secondary.opacity(0.55),
                                            lineWidth: 1))
                                .frame(width: 5.5, height: 5.5)
                            Text(mcp.pillLabel)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(mcp.enabledCount > 0 ? Color.secondary : Color.secondary.opacity(0.82))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(mcp.enabledCount > 0 ? 0.06 : 0.045)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(mcp.tooltipText)
                }
                PCodeThinkingToggle(shown: showsThinking, action: onToggleThinking)
                    .layoutPriority(0.9)
            }
            .frame(height: PCodeDock.statusStripHeight)
            .padding(.horizontal, 6)

            // Composer card matching `PCodeNativeSessionPaneContent.composerCard`.
            VStack(spacing: 0) {
                Text(PCodeComposerEditorView.placeholder)
                    .lineLimit(1)
                    .help(PCodeComposerEditorView.newlineHint)
                    .font(Font(PCodeTypography.shared.snapshot.proseNSFont()))
                    .foregroundStyle(ghostty.config.foregroundColor.opacity(0.38))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, PCodeComposerEditorView.horizontalInset + 5)
                    .padding(.vertical, PCodeComposerEditorView.verticalInset)
                    .frame(height: Self.editorHeight)
                    .contentShape(Rectangle())
                    .onTapGesture { onWake(.focusEditor) }

                HStack(spacing: 6) {
                    if let modelDisplay {
                        let isRateLimitFallback = !seed.rateLimitFallbackFrom.isEmpty
                        let team = seed.team
                        Button { onWake(.openModelPicker) } label: {
                            PCodeComposerModelPillLabel(
                                display: modelDisplay,
                                isRateLimitFallback: isRateLimitFallback,
                                showsChevron: true,
                                isDark: theme.isDark
                            )
                        }
                        .modifier(PCodeComposerControl())
                        .accessibilityLabel(team.map { "\($0.lead) → \($0.worker)" } ?? seed.model)
                        .help(
                            PCodeNativeSessionPaneContent.modelPillTooltip(
                                model: seed.model,
                                team: team,
                                rateLimitFallbackFrom: seed.rateLimitFallbackFrom,
                                interactive: true
                            )
                        )
                    }

                    if let effortLabel {
                        let isExplicit = effortLabel.lowercased() != "default"
                        let pillTint: Color = isExplicit ? Color(nsColor: theme.accent) : .primary
                        Button { onWake(.openEffortPopover) } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "brain")
                                    .font(.system(size: 10, weight: .medium))
                                Text(effortLabel == "persistent" ? "∞" : effortLabel)
                                    .accessibilityLabel(effortLabel)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isExplicit ? pillTint.opacity(0.92) : .secondary.opacity(0.82))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .contentShape(Capsule())
                        }
                        .modifier(PCodeComposerControl())
                        .layoutPriority(1)
                        .help("Thinking effort: \(effortLabel)")
                    }

                    let agentsDisplay = PCodeSessionAgentsPillDisplay.make(
                        policy: agentsPolicy,
                        activeCount: 0,
                        interactive: true
                    )
                    Button { onWake(.openAgentsPopover) } label: {
                        PCodeSessionAgentsPillLabel(
                            display: agentsDisplay,
                            accent: theme.accent,
                            isDark: theme.isDark
                        )
                    }
                    .modifier(PCodeComposerControl())
                    .layoutPriority(1)
                    .help(agentsDisplay.tooltip)
                    .accessibilityLabel(agentsDisplay.accessibilityLabel)

                    Spacer(minLength: 8)

                    if !seed.context.isEmpty {
                        previewContextMeter(text: seed.context, ratio: contextRatio)
                            .layoutPriority(1)
                    }

                    Button { onWake(.openSandboxPopover) } label: {
                        let enabled = seed.sandbox.enabled
                        let tint: Color = enabled ? .green : .primary
                        HStack(spacing: 3.5) {
                            Image(systemName: enabled ? "checkmark.shield" : "shield.slash")
                                .font(.system(size: 10, weight: .semibold))
                            Text(enabled ? "Sandbox" : "Full access")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(enabled ? tint.opacity(0.92) : .secondary.opacity(0.85))
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .contentShape(Capsule())
                    }
                    .modifier(PCodeComposerControl())
                    .layoutPriority(1)

                    Button { onWake(.cycleSendMode) } label: {
                        let isInterrupt = seed.sendMode == "interrupt"
                        let tint: Color = isInterrupt ? .orange : .primary
                        Text(seed.sendMode)
                            .font(.system(size: 10.5, weight: seed.sendMode == "steering" ? .regular : .medium))
                            .foregroundStyle(isInterrupt ? tint.opacity(0.92) : .secondary.opacity(0.78))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(tint.opacity(isInterrupt ? 0.09 : 0)))
                            .contentShape(Capsule())
                    }
                    .modifier(PCodeComposerControl())
                    .layoutPriority(1)

                    Image(systemName: "arrow.up")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.28))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.07)))
                        .layoutPriority(1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .frame(height: Self.toolbarHeight)
            }
            .background(
                shape
                    .fill(cardSurfaceColor)
                    .shadow(
                        color: .black.opacity(theme.isDark ? 0.28 : 0.08),
                        radius: theme.isDark ? 12 : 10,
                        x: 0,
                        y: theme.isDark ? 3 : 2))
            .overlay(
                shape
                    .strokeBorder(cardBorderColor, lineWidth: 1)
                    .allowsHitTesting(false))
            .contentShape(shape)
        }
        .padding(.horizontal, PCodeNativeSessionPaneContent.horizontalPadding)
        .frame(maxWidth: PCodeNativeSessionPaneContent.cardWidth(for: typography.snapshot)
            + 2 * PCodeNativeSessionPaneContent.horizontalPadding)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(ghostty.config.backgroundColor)
        .environment(\.colorScheme, colorScheme)
        .onAppear { refreshAgentsPolicy() }
        .onChange(of: sessionID) { _, _ in refreshAgentsPolicy() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshAgentsPolicy()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: PCodeAgentSettings.didChange)
                .receive(on: RunLoop.main)
        ) { notification in
            let dir = PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: sessionID)
            if PCodeSessionAgents.didChangeAffects(notification: notification, sessionDirectory: dir) {
                refreshAgentsPolicy()
            }
        }
    }

    private func refreshAgentsPolicy() {
        let dir = PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: sessionID)
        agentsPolicy = PCodeSessionAgents.loadPolicy(sessionDirectory: dir)
    }

    private func previewContextMeter(text: String, ratio: Double?) -> some View {
        let tint: Color = {
            guard let ratio else { return .secondary }
            if ratio >= 0.90 { return .red.opacity(0.9) }
            if ratio >= 0.75 { return .orange.opacity(0.9) }
            return .secondary
        }()
        let barHeight: CGFloat = 2.5
        return Text(PCodeNativeSessionPaneContent.contextLabel(text))
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(tint.opacity(0.85))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .overlay(alignment: .bottom) {
                if let ratio {
                    GeometryReader { proxy in
                        let fillWidth: CGFloat = ratio > 0 ? max(2, proxy.size.width * ratio) : 0
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.10))
                            if fillWidth > 0 {
                                Capsule(style: .continuous)
                                    .fill(tint.opacity(0.85))
                                    .frame(width: fillWidth)
                            }
                        }
                    }
                    .frame(height: barHeight)
                    .offset(y: barHeight + 2)
                }
            }
            .padding(.horizontal, 4)
            .help("Context window usage")
    }
}
