import AppKit
import Foundation

/// The terminal editor's vi settings (`pcode.preferences`), read when a composer is made
/// and again when Settings › Advanced changes them: `editing_mode vi`, the `vi_key_prefix`
/// leader, `vi_escape_sequence` (such as `jj`) and `vi_wrapped_rows`.
struct ViSettings: Equatable {
    /// Posted after Settings saves them, so open composers re-read them.
    static let didChange = Notification.Name("PCodeViSettingsDidChange")

    var enabled = false
    /// One printable key that, in normal mode, starts a leader shortcut (`bindings.json`).
    var leader: String?
    /// Typed in insert mode, leaves it as Escape does. Nil when only Escape does.
    var escapeSequence: String?
    /// j/k move by wrapped row, as vim's gj/gk.
    var wrappedRows = true

    init(enabled: Bool = false, leader: String? = nil, escapeSequence: String? = nil, wrappedRows: Bool = true) {
        self.enabled = enabled
        self.leader = leader
        self.escapeSequence = escapeSequence
        self.wrappedRows = wrappedRows
    }

    init(preferences: [String: Any]) {
        enabled = (preferences["editing_mode"] as? String) == "vi"
        leader = Self.leader(preferences["vi_key_prefix"] as? String ?? "off")
        let sequence = preferences["vi_escape_sequence"] as? String ?? "escape"
        escapeSequence = Self.isValidEscapeSequence(sequence) ? sequence : nil
        wrappedRows = (preferences["vi_wrapped_rows"] as? String) != "off"
    }

    static func load() -> ViSettings { ViSettings(preferences: Preferences.load()) }

    /// As `pcode.preferences` accepts `vi_escape_sequence`: printable, no whitespace,
    /// and not the word `escape` (which means Escape alone).
    static func isValidEscapeSequence(_ value: String) -> Bool {
        value != "escape" && !value.isEmpty && value.unicodeScalars.allSatisfy(isPrintableKey)
    }

    /// Python's `str.isprintable()` without whitespace: no control, format, private-use
    /// or unassigned characters, so the terminal accepts whatever the app saves.
    private static func isPrintableKey(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .unassigned, .surrogate,
             .spaceSeparator, .lineSeparator, .paragraphSeparator:
            return false
        default:
            return !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    /// Each setting as `preferences.json` stores it, nil (unset) for its default, as
    /// `pcode config unset` leaves it.
    var preferenceValues: [String: String?] {
        [
            "editing_mode": enabled ? "vi" : nil,
            "vi_key_prefix": leader.map { $0 == " " ? "<space>" : $0 },
            "vi_escape_sequence": escapeSequence,
            "vi_wrapped_rows": wrappedRows ? nil : "off",
        ]
    }

    /// Write the settings that differ from `previous`, leaving the rest of the file
    /// (and anything set from the terminal meanwhile) alone, then tell open composers.
    func save(over previous: ViSettings, environment: [String: String] = ProcessInfo.processInfo.environment) {
        let old = previous.preferenceValues
        let changed = preferenceValues.filter { key, value in old[key] != value }
        guard !changed.isEmpty else { return }
        for (key, value) in changed.sorted(by: { $0.key < $1.key }) {
            Preferences.set(key, value: value, environment: environment)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// As `pcode.preferences.parse_vi_key_prefix`: off, `<space>`, or one printable
    /// non-whitespace character. Anything else is no leader.
    static func leader(_ value: String) -> String? {
        if value == "<space>" { return " " }
        // One code point, as Python's `len(value) == 1`: no flags or skin-toned emoji.
        guard value.unicodeScalars.count == 1, value.unicodeScalars.allSatisfy(isPrintableKey) else { return nil }
        return value
    }
}

/// What a key after the leader does: `pcode.keymap`'s defaults with the user's
/// `bindings.json` (`/bind`, `/unbind`) on top, read at each press as the terminal does
/// after `/bind`.
enum ViLeaderBindings {
    /// `pcode.keymap.DEFAULT_ACTIONS` and `DEFAULT_COMMANDS`.
    static let defaults: [String: String] = [
        "s": "@send-mode",
        "l": "@model",
        "n": "@effort-up",
        "p": "@effort-down",
        "o": "@tasks",
        "t": "@thinking",
        "g": "@commands",
        "^": "@previous-session",
        "y": "@copy",
        "q": "@side-threads",
        "\\": "@next-side-thread",
        "v": "/paste-image",
        "z": "/show-edits",
        "]": "/group-tools",
    ]

    /// How the leader hint names a target. Actions the app has no counterpart for are absent.
    static let labels: [String: String] = [
        "@send-mode": "send mode",
        "@model": "model",
        "@effort-up": "effort up",
        "@effort-down": "effort down",
        "@tasks": "plan",
        "@previous-session": "previous session",
        "@copy": "copy",
        "@side-threads": "side chat",
        "@next-side-thread": "next thread",
    ]

    static func url(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        Preferences.url(environment: environment)
            .deletingLastPathComponent().appendingPathComponent("bindings.json")
    }

    /// `defaults` with `overrides` applied: a command or `@action` replaces a key, null unbinds it.
    static func merged(_ overrides: [String: Any]) -> [String: String] {
        var result = defaults
        for (key, value) in overrides {
            if value is NSNull {
                result.removeValue(forKey: key)
            } else if let target = value as? String, target.hasPrefix("/") || target.hasPrefix("@") {
                result[key] = target
            }
        }
        return result
    }

    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        guard let data = try? Data(contentsOf: url(environment: environment)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return defaults }
        return merged(object)
    }

    /// Only what the user bound with `/bind`: Quick Keys lists these under `x`.
    static func custom(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let bindings = load(environment: environment)
        return bindings.filter { defaults[$0.key] != $0.value && $0.key.count == 1 }
    }

    /// `s send mode · l model · …`: what the leader can do here, for a hint.
    static func hint(_ bindings: [String: String]) -> String {
        bindings.keys.sorted().compactMap { key in
            guard let target = bindings[key] else { return nil }
            let label = target.hasPrefix("/") ? target : labels[target]
            return label.map { "\(key) \($0)" }
        }.joined(separator: " · ")
    }
}

/// The text a vi engine edits: the composer's text view, or a plain buffer in tests.
protocol ViBuffer: AnyObject {
    var viText: NSString { get }
    var viSelection: NSRange { get set }
    /// Replace `range` as one undoable edit.
    func viReplace(_ range: NSRange, with text: String)
    func viBeginChange()
    func viEndChange()
    func viUndo()
    func viRedo()
    /// Move the caret one wrapped row up (-1) or down (+1); false on the first or last row.
    func viMoveRow(_ delta: Int) -> Bool
    /// Delete the character before the caret as typing's Delete does, in typing's undo step.
    func viDeleteBackward()
}

/// One key press as the vi engine sees it.
struct ViKey: Equatable {
    /// The typed text, Shift applied (`A`, `$`).
    var text: String
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags

    init(text: String, keyCode: UInt16 = 0, modifiers: NSEvent.ModifierFlags = []) {
        self.text = text
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection([.shift, .control, .option, .command])
    }

    init(event: NSEvent) {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // Ctrl chords type control characters; name them by their letter.
        let text = mods.contains(.control) ? event.charactersIgnoringModifiers : event.characters
        self.init(text: text ?? "", keyCode: event.keyCode, modifiers: mods)
    }

    static func escape() -> ViKey { ViKey(text: "\u{1b}", keyCode: 53) }

    /// Escape, or Ctrl+[ as vim takes it.
    var isEscape: Bool { (keyCode == 53 && modifiers.isEmpty) || (modifiers == .control && text == "[") }
}

/// Vi editing for the native composer, after prompt_toolkit's vi mode in the terminal:
/// insert, normal, visual and visual-line modes; counts; h j k l w b e W B E 0 ^ $ gg G
/// f F t T ; , motions; d c y operators (dd cc yy D C Y x X s S); p P r ~ J u Ctrl+R;
/// i a I A o O. Enter still sends and Escape in normal mode still closes the /btw chat.
/// The leader (`vi_key_prefix`) runs a `bindings.json` shortcut from normal mode.
final class ViEngine {
    enum Mode: Equatable {
        case insert, normal, visual, visualLine

        /// Fixed 6-character monospaced badge label so switching modes never jumps layout.
        var badgeLabel: String {
            switch self {
            case .insert: "INSERT"
            case .normal: "NORMAL"
            case .visual: "VISUAL"
            case .visualLine: "V-LINE"
            }
        }

        /// Spoken name for VoiceOver and tooltips.
        var accessibilityName: String {
            switch self {
            case .insert: "Vi insert mode"
            case .normal: "Vi normal mode"
            case .visual: "Vi visual mode"
            case .visualLine: "Vi visual line mode"
            }
        }
    }

    enum Outcome: Equatable {
        /// Not vi's: the composer's own keys (or `NSTextView`'s) take it.
        case pass
        case handled
        case action(ComposerTextView.Action)
        /// The leader was pressed; the next key picks a shortcut.
        case leaderPending
        /// The key pressed after the leader.
        case leader(String)
    }

    /// prompt_toolkit's `timeoutlen`: a slower second key of `jj` is typed, not a sequence.
    static let sequenceTimeout: TimeInterval = 1

    let settings: ViSettings
    private(set) var mode: Mode = .insert {
        didSet { if mode != oldValue { onModeChange?(mode) } }
    }
    var onModeChange: ((Mode) -> Void)?
    /// Fired when a pending leader sequence is cancelled without running a shortcut.
    var onLeaderCancel: (() -> Void)?

    private var count: Int?
    private var operatorCount: Int?
    private var pendingOperator: Character?
    private var pendingG = false
    private var pendingFind: Character?
    private var pendingReplace = false
    private var pendingLeader = false
    /// `i` or `a` after an operator (or in visual mode): a text object follows.
    private var pendingTextObject: Character?
    private var lastFind: (kind: Character, target: String)?
    private var register = ""
    private var registerLinewise = false
    private var visualAnchor = 0
    private var visualCursor = 0
    private var visualSelection = NSRange(location: NSNotFound, length: 0)
    private var goalColumn: Int?
    private var escapeTyped = ""
    private var escapeTime: TimeInterval = 0
    private var text: NSString = ""

    init(settings: ViSettings) {
        self.settings = settings
    }

    /// Back to insert mode, as a fresh prompt starts.
    func reset() {
        clearPending()
        escapeTyped = ""
        mode = .insert
    }

    var isPending: Bool {
        count != nil || pendingOperator != nil || pendingG || pendingFind != nil || pendingReplace
            || pendingLeader || pendingTextObject != nil
    }

    /// Cancel any pending leader, operator, motion, or count state. Returns true if anything was pending.
    @discardableResult
    func cancelPending() -> Bool {
        guard isPending else { return false }
        clearPending()
        return true
    }

    func handle(
        _ key: ViKey, in buffer: ViBuffer,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Outcome {
        text = buffer.viText
        return mode == .insert ? handleInsert(key, buffer, now: now) : handleCommand(key, buffer)
    }

    // MARK: Insert mode

    private func handleInsert(_ key: ViKey, _ buffer: ViBuffer, now: TimeInterval) -> Outcome {
        if key.isEscape {
            escapeTyped = ""
            enterNormal(buffer, fromInsert: true)
            return .handled
        }
        guard let sequence = settings.escapeSequence, key.modifiers.subtracting(.shift).isEmpty,
              key.text.count == 1
        else {
            escapeTyped = ""
            return .pass
        }
        if !escapeTyped.isEmpty, now - escapeTime > Self.sequenceTimeout { escapeTyped = "" }
        let candidate = escapeTyped + key.text
        guard sequence.hasPrefix(candidate) else {
            escapeTyped = sequence.hasPrefix(key.text) ? key.text : ""
            escapeTime = now
            if escapeTyped == sequence { return finishSequence(buffer) }
            return .pass
        }
        escapeTyped = candidate
        escapeTime = now
        return candidate == sequence ? finishSequence(buffer) : .pass
    }

    /// The last key of the escape sequence: take back the keys of it already typed.
    private func finishSequence(_ buffer: ViBuffer) -> Outcome {
        let typed = String(escapeTyped.dropLast())
        let length = (typed as NSString).length
        let caret = buffer.viSelection
        if length > 0, caret.length == 0, caret.location >= length {
            let range = NSRange(location: caret.location - length, length: length)
            if text.substring(with: range) == typed {
                // As Delete, so `u` afterwards undoes the typing, not just this.
                for _ in typed { buffer.viDeleteBackward() }
                text = buffer.viText
            }
        }
        escapeTyped = ""
        enterNormal(buffer, fromInsert: true)
        return .handled
    }

    private func enterNormal(_ buffer: ViBuffer, fromInsert: Bool) {
        clearPending()
        let selection = buffer.viSelection
        var caret = selection.location
        if fromInsert, selection.length == 0, caret > lineStart(caret) { caret = prev(caret) }
        mode = .normal
        buffer.viSelection = NSRange(location: clampNormal(caret), length: 0)
    }

    private func enterInsert(_ buffer: ViBuffer, at location: Int) {
        clearPending()
        mode = .insert
        buffer.viSelection = NSRange(location: min(max(0, location), text.length), length: 0)
    }

    // MARK: Normal and visual mode

    private func handleCommand(_ key: ViKey, _ buffer: ViBuffer) -> Outcome {
        syncSelection(buffer)
        if key.isEscape {
            if isPending || mode != .normal {
                clearPending()
                if mode != .normal { exitVisual(buffer) }
                return .handled
            }
            return .pass
        }
        let mods = key.modifiers
        if pendingLeader, mods.contains(.control) || mods.contains(.command) || key.text == settings.leader {
            // As the terminal's leader menu: Ctrl+C or the leader again dismisses it.
            clearPending()
            return .handled
        }
        if isPending, mods == .control, key.text.lowercased() == "c" {
            // Ctrl+C cancels a pending operator, motion, or count before clearing the draft.
            clearPending()
            return .handled
        }
        if mods == .control, key.text.lowercased() == "r", !isPending {
            buffer.viRedo()
            afterUndo(buffer)
            return .handled
        }
        if mods.contains(.command) || mods.contains(.control) { return .pass }
        let isReturn = key.keyCode == 36 || key.keyCode == 76
        if pendingReplace, isReturn, mods.isEmpty {
            // r<Enter> splits the line, as vim's.
            return command("\n", buffer)
        }
        let composerKeys: Set<UInt16> = [36, 76, 48, 51, 115, 116, 117, 119, 121, 123, 124, 125, 126]
        if isPending, composerKeys.contains(key.keyCode) {
            // A half-typed command (the leader, `d`, `r`…) is dropped, never sent or completed.
            clearPending()
            return .handled
        }
        switch key.keyCode {
        case 48:
            // Tab completes only in insert mode, as the terminal's.
            return .handled
        case 36, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126:
            // Return, Home, PgUp, Fwd-Delete, End, PgDn, arrows: the composer's own.
            return .pass
        case 51:
            // Delete moves left, as vim's Backspace.
            return command("h", buffer)
        default:
            break
        }
        // Anything else typed (an Option character, a dead key) inserts nothing here.
        guard key.text.count == 1 else { return .handled }
        if pendingLeader {
            pendingLeader = false
            return .leader(key.text)
        }
        if let leader = settings.leader, key.text == leader, mode == .normal, !isPending {
            pendingLeader = true
            return .leaderPending
        }
        return command(Character(key.text), buffer)
    }

    private func command(_ ch: Character, _ buffer: ViBuffer) -> Outcome {
        let caret = mode == .normal ? buffer.viSelection.location : visualCursor
        if pendingReplace {
            pendingReplace = false
            replaceCharacters(with: ch, at: caret, buffer)
            clearPending()
            return .handled
        }
        if let kind = pendingFind {
            pendingFind = nil
            lastFind = (kind, String(ch))
            return runMotion(find(kind, String(ch), from: caret, count: totalCount), from: caret, buffer)
        }
        if pendingG {
            pendingG = false
            switch ch {
            case "g":
                let line = count.map { $0 * (operatorCount ?? 1) }
                return runMotion(lineMotion(line: line ?? 1), from: caret, buffer)
            case "j", "k":
                return moveRows(ch == "j" ? 1 : -1, from: caret, buffer, wrapped: true)
            default:
                clearPending()
                return .handled
            }
        }
        if let kind = pendingTextObject {
            pendingTextObject = nil
            guard let range = textObject(kind, ch, at: caret) else {
                clearPending()
                return .handled
            }
            if let op = pendingOperator {
                applyRange(op, range, buffer)
            } else {
                visualAnchor = range.location
                visualCursor = max(range.location, prev(NSMaxRange(range)))
                mode = .visual
                showVisual(buffer)
            }
            return .handled
        }
        if let digit = ch.wholeNumberValue, ch.isASCII, digit > 0 || count != nil {
            count = (count ?? 0) * 10 + digit
            return .handled
        }
        if mode != .normal, let outcome = visualCommand(ch, buffer) { return outcome }
        if mode == .normal, let outcome = normalCommand(ch, caret, buffer) { return outcome }
        if let outcome = motionCommand(ch, caret, buffer) { return outcome }
        clearPending()
        return .handled
    }

    private var totalCount: Int { (operatorCount ?? 1) * (count ?? 1) }

    /// Keys that move (alone, after an operator, or in visual mode).
    private func motionCommand(_ ch: Character, _ caret: Int, _ buffer: ViBuffer) -> Outcome? {
        let n = totalCount
        switch ch {
        case "g": pendingG = true; return .handled
        case "f", "F", "t", "T": pendingFind = ch; return .handled
        case ";", ",":
            guard let last = lastFind else { clearPending(); return .handled }
            let kind = ch == ";" ? last.kind : reversed(last.kind)
            return runMotion(find(kind, last.target, from: caret, count: n), from: caret, buffer)
        case "j", "k":
            return moveRows(ch == "j" ? 1 : -1, from: caret, buffer, wrapped: settings.wrappedRows)
        case "G":
            let line = count.map { $0 * (operatorCount ?? 1) } ?? Int.max
            return runMotion(lineMotion(line: line), from: caret, buffer)
        default:
            guard let motion = simpleMotion(ch, from: caret, count: n) else { return nil }
            return runMotion(motion, from: caret, buffer)
        }
    }

    private func normalCommand(_ ch: Character, _ caret: Int, _ buffer: ViBuffer) -> Outcome? {
        let n = count ?? 1
        if let op = pendingOperator {
            if ch == "i" || ch == "a" {
                pendingTextObject = ch
                return .handled
            }
            if ch == op {
                // dd, cc, yy: whole lines.
                let lines = totalCount
                var end = caret
                for _ in 1..<max(1, lines) where lineEnd(end) < text.length { end = lineEnd(end) + 1 }
                apply(op, Motion(target: end, linewise: true), from: caret, buffer)
                return .handled
            }
            return nil
        }
        switch ch {
        case "d", "c", "y":
            pendingOperator = ch
            operatorCount = count
            count = nil
            return .handled
        case "D": return operate("d", "$", caret, buffer)
        case "C": return operate("c", "$", caret, buffer)
        case "Y":
            pendingOperator = "y"
            return normalCommand("y", caret, buffer)
        case "x":
            guard lineEnd(caret) > caret else { clearPending(); return .handled }
            return operate("d", "l", caret, buffer)
        case "X":
            guard caret > lineStart(caret) else { clearPending(); return .handled }
            return operate("d", "h", caret, buffer)
        case "s": return lineEnd(caret) > caret ? operate("c", "l", caret, buffer) : insert(at: caret, buffer)
        case "S":
            pendingOperator = "c"
            return normalCommand("c", caret, buffer)
        case "i": return insert(at: caret, buffer)
        case "a": return insert(at: caret < lineEnd(caret) ? next(caret) : caret, buffer)
        case "I": return insert(at: firstNonBlank(caret), buffer)
        case "A": return insert(at: lineEnd(caret), buffer)
        case "o":
            let end = lineEnd(caret)
            edit(buffer) { buffer.viReplace(NSRange(location: end, length: 0), with: "\n") }
            text = buffer.viText
            return insert(at: end + 1, buffer)
        case "O":
            let start = lineStart(caret)
            edit(buffer) { buffer.viReplace(NSRange(location: start, length: 0), with: "\n") }
            text = buffer.viText
            return insert(at: start, buffer)
        case "p", "P": paste(after: ch == "p", count: n, at: caret, buffer); return .handled
        case "r": pendingReplace = true; return .handled
        case "~": toggleCase(count: n, at: caret, buffer); return .handled
        case "J": join(count: max(2, n), at: caret, buffer); return .handled
        case "u":
            for _ in 0..<n { buffer.viUndo() }
            afterUndo(buffer)
            return .handled
        case "v", "V":
            mode = ch == "v" ? .visual : .visualLine
            visualAnchor = caret
            visualCursor = caret
            clearPending()
            showVisual(buffer)
            return .handled
        default:
            return nil
        }
    }

    private func visualCommand(_ ch: Character, _ buffer: ViBuffer) -> Outcome? {
        let range = visualRange()
        let linewise = mode == .visualLine
        switch ch {
        case "i", "a":
            pendingTextObject = ch
            return .handled
        case "v", "V":
            let target: Mode = ch == "v" ? .visual : .visualLine
            if mode == target {
                exitVisual(buffer)
            } else {
                mode = target
                showVisual(buffer)
            }
            clearPending()
            return .handled
        case "o":
            swap(&visualAnchor, &visualCursor)
            showVisual(buffer)
            return .handled
        case "d", "x", "X", "D":
            yank(range, linewise: linewise || ch == "X" || ch == "D")
            remove(linewiseRange(range, linewise: linewise || ch == "X" || ch == "D"), buffer)
            return .handled
        case "c", "s":
            yank(range, linewise: linewise)
            // Changed lines leave one empty line to type on.
            let target = linewise ? lineContents(range) : range
            mode = .normal
            edit(buffer) { buffer.viReplace(target, with: "") }
            text = buffer.viText
            return insert(at: target.location, buffer)
        case "y":
            yank(range, linewise: linewise)
            exitVisual(buffer, at: range.location)
            return .handled
        case "~", "u", "U":
            return changeCase(ch, buffer)
        case "p", "P":
            // The selection's text goes to the register, as vim's.
            let replacement = register
            yank(range, linewise: linewise)
            edit(buffer) { buffer.viReplace(range, with: replacement) }
            text = buffer.viText
            exitVisual(buffer, at: range.location)
            return .handled
        default:
            return nil
        }
    }

    // MARK: Motions

    private struct Motion {
        var target: Int
        var inclusive = false
        var linewise = false
        /// A move the user asked for that went nowhere (`f` with no match).
        var failed = false
    }

    private func simpleMotion(_ ch: Character, from caret: Int, count n: Int) -> Motion? {
        let operating = pendingOperator != nil || mode != .normal
        switch ch {
        case "h":
            var target = caret
            for _ in 0..<n where target > lineStart(caret) { target = prev(target) }
            return Motion(target: target)
        case "l", " ":
            let limit = operating ? lineEnd(caret) : lastCharStart(caret)
            var target = caret
            for _ in 0..<n where target < limit { target = next(target) }
            return Motion(target: min(target, max(caret, limit)))
        case "0": return Motion(target: lineStart(caret))
        case "^", "_": return Motion(target: firstNonBlank(caret))
        case "$":
            var line = caret
            for _ in 1..<max(1, n) where lineEnd(line) < text.length { line = lineEnd(line) + 1 }
            return Motion(target: lastCharStart(line), inclusive: true)
        case "w", "W":
            var target = caret
            if pendingOperator == "c", cls(caret, big: ch == "W") != 0 {
                // cw changes to the end of the word, as vim's ce.
                for _ in 0..<n { target = wordEnd(from: target, big: ch == "W") }
                return Motion(target: target, inclusive: true)
            }
            for _ in 0..<n { target = wordStart(from: target, big: ch == "W") }
            // Under an operator, a word move onto a later line stops at the end of the
            // line before (`dw` on a line's last word keeps the newline and indent).
            if pendingOperator != nil, lineStart(target) > lineStart(caret), target > lineStart(target),
               text.substring(with: NSRange(location: lineStart(target), length: target - lineStart(target)))
                   .allSatisfy({ $0 == " " || $0 == "\t" })
            {
                target = lineStart(target) - 1
            }
            return Motion(target: target)
        case "b", "B":
            var target = caret
            for _ in 0..<n { target = wordBack(from: target, big: ch == "B") }
            return Motion(target: target)
        case "e", "E":
            var target = caret
            for _ in 0..<n { target = wordEnd(from: target, big: ch == "E") }
            return Motion(target: target, inclusive: true)
        default:
            return nil
        }
    }

    private func lineMotion(line: Int) -> Motion {
        var start = 0
        var current = 1
        while current < line, lineEnd(start) < text.length {
            start = lineEnd(start) + 1
            current += 1
        }
        return Motion(target: firstNonBlank(start), linewise: true)
    }

    private func reversed(_ kind: Character) -> Character {
        switch kind {
        case "f": return "F"
        case "F": return "f"
        case "t": return "T"
        default: return "t"
        }
    }

    private func find(_ kind: Character, _ target: String, from caret: Int, count n: Int) -> Motion {
        let forward = kind == "f" || kind == "t"
        let start = lineStart(caret)
        let end = lineEnd(caret)
        var position = caret
        var found = 0
        // A repeated t/T starts past the character it stopped before.
        if kind == "t", next(position) < end, substring(at: next(position)) == target { position = next(position) }
        if kind == "T", prev(position) > start, substring(at: prev(position)) == target { position = prev(position) }
        while found < n {
            if forward {
                position = next(position)
                guard position < end else { return Motion(target: caret, failed: true) }
            } else {
                guard position > start else { return Motion(target: caret, failed: true) }
                position = prev(position)
            }
            if substring(at: position) == target { found += 1 }
        }
        switch kind {
        case "t": position = prev(position)
        case "T": position = next(position)
        default: break
        }
        return Motion(target: position, inclusive: forward)
    }

    private func moveRows(_ delta: Int, from caret: Int, _ buffer: ViBuffer, wrapped: Bool) -> Outcome {
        let n = totalCount
        if pendingOperator == nil, mode == .normal, wrapped {
            var moved = 0
            while moved < n, buffer.viMoveRow(delta) { moved += 1 }
            let target = clampNormal(buffer.viSelection.location)
            buffer.viSelection = NSRange(location: target, length: 0)
            clearPending()
            if moved == 0 { return .action(delta < 0 ? .historyPrevious : .historyNext) }
            return .handled
        }
        let column = goalColumn ?? (caret - lineStart(caret))
        var line = lineStart(caret)
        var moved = 0
        while moved < n {
            if delta > 0 {
                guard lineEnd(line) < text.length else { break }
                line = lineEnd(line) + 1
            } else {
                guard line > 0 else { break }
                line = lineStart(line - 1)
            }
            moved += 1
        }
        if moved == 0 {
            if pendingOperator == nil, mode == .normal {
                clearPending()
                return .action(delta < 0 ? .historyPrevious : .historyNext)
            }
            clearPending()
            return .handled
        }
        let limit = mode == .normal ? lastCharStart(line) : lineEnd(line)
        let target = snap(min(line + column, max(line, limit)))
        let outcome = runMotion(Motion(target: target, linewise: true), from: caret, buffer)
        goalColumn = column
        return outcome
    }

    private func runMotion(_ motion: Motion, from caret: Int, _ buffer: ViBuffer) -> Outcome {
        goalColumn = nil
        if motion.failed {
            clearPending()
            return .handled
        }
        if let op = pendingOperator {
            apply(op, motion, from: caret, buffer)
            return .handled
        }
        clearPending()
        if mode == .normal {
            buffer.viSelection = NSRange(location: clampNormal(motion.target), length: 0)
        } else {
            visualCursor = min(motion.target, text.length)
            showVisual(buffer)
        }
        return .handled
    }

    // MARK: Operators

    private func operate(_ op: Character, _ motion: Character, _ caret: Int, _ buffer: ViBuffer) -> Outcome {
        pendingOperator = op
        operatorCount = count
        count = nil
        guard let resolved = simpleMotion(motion, from: caret, count: totalCount) else {
            clearPending()
            return .handled
        }
        return runMotion(resolved, from: caret, buffer)
    }

    private func apply(_ op: Character, _ motion: Motion, from caret: Int, _ buffer: ViBuffer) {
        clearPending()
        let lo = min(caret, motion.target)
        var hi = max(caret, motion.target)
        if motion.linewise {
            let lines = NSRange(location: lineStart(lo), length: lineEnd(hi) - lineStart(lo))
            yank(lines, linewise: true)
            switch op {
            case "d": remove(linewiseRange(lines, linewise: true), buffer)
            case "c":
                edit(buffer) { buffer.viReplace(lines, with: "") }
                text = buffer.viText
                _ = insert(at: lines.location, buffer)
            default:
                buffer.viSelection = NSRange(location: clampNormal(motion.target < caret ? motion.target : caret), length: 0)
            }
            return
        }
        if motion.inclusive {
            hi = hi < lineEnd(hi) ? next(hi) : hi
        } else if hi > lo, hi == lineStart(hi), lineStart(hi) > lineStart(lo) {
            // An exclusive move that lands at the start of a later line stops at the end
            // of the line before (`dw` on a line's last word keeps the newline).
            hi -= 1
        }
        applyRange(op, NSRange(location: lo, length: max(0, hi - lo)), buffer)
    }

    /// A charwise `op` over `range` (a motion's span or a text object).
    private func applyRange(_ op: Character, _ range: NSRange, _ buffer: ViBuffer) {
        clearPending()
        let lo = range.location
        yank(range, linewise: false)
        switch op {
        case "d":
            edit(buffer) { buffer.viReplace(range, with: "") }
            text = buffer.viText
            buffer.viSelection = NSRange(location: clampNormal(lo), length: 0)
        case "c":
            edit(buffer) { buffer.viReplace(range, with: "") }
            text = buffer.viText
            _ = insert(at: lo, buffer)
        default:
            buffer.viSelection = NSRange(location: clampNormal(lo), length: 0)
        }
    }

    /// The lines in `range` with one newline beside them, so deleting leaves no blank line.
    private func linewiseRange(_ range: NSRange, linewise: Bool) -> NSRange {
        guard linewise else { return range }
        let start = lineStart(range.location)
        let end = lineEnd(NSMaxRange(range) > range.location ? NSMaxRange(range) - 1 : range.location)
        if end < text.length { return NSRange(location: start, length: end + 1 - start) }
        if start > 0 { return NSRange(location: start - 1, length: end - start + 1) }
        return NSRange(location: start, length: end - start)
    }

    /// The lines `range` touches, without their final newline.
    private func lineContents(_ range: NSRange) -> NSRange {
        let start = lineStart(range.location)
        let end = lineEnd(NSMaxRange(range) > range.location ? NSMaxRange(range) - 1 : range.location)
        return NSRange(location: start, length: end - start)
    }

    private func remove(_ range: NSRange, _ buffer: ViBuffer) {
        edit(buffer) { buffer.viReplace(range, with: "") }
        text = buffer.viText
        mode = .normal
        clearPending()
        let caret = min(range.location, text.length)
        buffer.viSelection = NSRange(
            location: registerLinewise ? firstNonBlank(caret) : clampNormal(caret), length: 0)
    }

    private func yank(_ range: NSRange, linewise: Bool) {
        if linewise {
            let start = lineStart(range.location)
            let end = lineEnd(NSMaxRange(range) > range.location ? NSMaxRange(range) - 1 : range.location)
            register = text.substring(with: NSRange(location: start, length: end - start)) + "\n"
        } else {
            register = text.substring(with: range)
        }
        registerLinewise = linewise
    }

    private func insert(at location: Int, _ buffer: ViBuffer) -> Outcome {
        enterInsert(buffer, at: location)
        return .handled
    }

    private func paste(after: Bool, count n: Int, at caret: Int, _ buffer: ViBuffer) {
        clearPending()
        guard !register.isEmpty else { return }
        if registerLinewise {
            let lines = String(repeating: register, count: n)
            if after {
                let end = lineEnd(caret)
                let body = "\n" + String(lines.dropLast())
                edit(buffer) { buffer.viReplace(NSRange(location: end, length: 0), with: body) }
                text = buffer.viText
                buffer.viSelection = NSRange(location: firstNonBlank(end + 1), length: 0)
            } else {
                let start = lineStart(caret)
                edit(buffer) { buffer.viReplace(NSRange(location: start, length: 0), with: lines) }
                text = buffer.viText
                buffer.viSelection = NSRange(location: firstNonBlank(start), length: 0)
            }
            return
        }
        let body = String(repeating: register, count: n)
        let at = after && caret < lineEnd(caret) ? next(caret) : caret
        edit(buffer) { buffer.viReplace(NSRange(location: at, length: 0), with: body) }
        text = buffer.viText
        let end = at + (body as NSString).length
        buffer.viSelection = NSRange(location: clampNormal(max(at, prev(end))), length: 0)
    }

    private func replaceCharacters(with ch: Character, at caret: Int, _ buffer: ViBuffer) {
        let n = count ?? 1
        var end = caret
        for _ in 0..<n {
            guard end < lineEnd(caret) else { return }
            end = next(end)
        }
        let replacement = String(repeating: String(ch), count: n)
        edit(buffer) { buffer.viReplace(NSRange(location: caret, length: end - caret), with: replacement) }
        text = buffer.viText
        let last = caret + (replacement as NSString).length
        buffer.viSelection = NSRange(location: clampNormal(prev(last)), length: 0)
    }

    private func toggleCase(count n: Int, at caret: Int, _ buffer: ViBuffer) {
        clearPending()
        var end = caret
        for _ in 0..<n where end < lineEnd(caret) { end = next(end) }
        guard end > caret else { return }
        let range = NSRange(location: caret, length: end - caret)
        let toggled = String(text.substring(with: range).map { ch -> String in
            let s = String(ch)
            return s == s.uppercased() ? s.lowercased() : s.uppercased()
        }.joined())
        edit(buffer) { buffer.viReplace(range, with: toggled) }
        text = buffer.viText
        let after = caret + (toggled as NSString).length
        buffer.viSelection = NSRange(location: clampNormal(min(after, lastCharStart(caret))), length: 0)
    }

    private func changeCase(_ ch: Character, _ buffer: ViBuffer) -> Outcome {
        let range = visualRange()
        let original = text.substring(with: range)
        let changed: String
        switch ch {
        case "u": changed = original.lowercased()
        case "U": changed = original.uppercased()
        default:
            changed = original.map { c -> String in
                let s = String(c)
                return s == s.uppercased() ? s.lowercased() : s.uppercased()
            }.joined()
        }
        edit(buffer) { buffer.viReplace(range, with: changed) }
        text = buffer.viText
        exitVisual(buffer, at: range.location)
        return .handled
    }

    private func join(count n: Int, at caret: Int, _ buffer: ViBuffer) {
        clearPending()
        var joinAt = caret
        edit(buffer) {
            for _ in 1..<n {
                let end = lineEnd(joinAt)
                guard end < text.length else { break }
                var next = end + 1
                while next < text.length, [32, 9].contains(text.character(at: next)) { next += 1 }
                let nextEmpty = next >= text.length || text.character(at: next) == 10
                let before = end > lineStart(end) ? text.character(at: end - 1) : 10
                let glue = nextEmpty || [32, 9].contains(before) || end == lineStart(end) ? "" : " "
                buffer.viReplace(NSRange(location: end, length: next - end), with: glue)
                text = buffer.viText
                joinAt = end
            }
        }
        buffer.viSelection = NSRange(location: clampNormal(joinAt), length: 0)
    }

    private func edit(_ buffer: ViBuffer, _ body: () -> Void) {
        buffer.viBeginChange()
        body()
        buffer.viEndChange()
    }

    private func afterUndo(_ buffer: ViBuffer) {
        text = buffer.viText
        clearPending()
        let selection = buffer.viSelection
        mode = .normal
        buffer.viSelection = NSRange(location: clampNormal(min(selection.location, text.length)), length: 0)
    }

    // MARK: Visual mode

    /// What visual mode covers: anchor to cursor, the cursor's character included.
    private func visualRange() -> NSRange {
        let lo = min(visualAnchor, visualCursor, text.length)
        let hi = min(max(visualAnchor, visualCursor), text.length)
        if mode == .visualLine {
            let start = lineStart(lo)
            let end = lineEnd(hi)
            return NSRange(location: start, length: min(text.length, end + 1) - start)
        }
        return NSRange(location: lo, length: next(hi) - lo)
    }

    private func showVisual(_ buffer: ViBuffer) {
        visualSelection = visualRange()
        buffer.viSelection = visualSelection
    }

    private func exitVisual(_ buffer: ViBuffer, at location: Int? = nil) {
        clearPending()
        mode = .normal
        buffer.viSelection = NSRange(location: clampNormal(location ?? visualCursor), length: 0)
    }

    /// A click or drag moved the selection behind vi's back: follow it.
    private func syncSelection(_ buffer: ViBuffer) {
        let selection = buffer.viSelection
        if mode != .normal, selection != visualSelection {
            if selection.length > 0 {
                visualAnchor = selection.location
                visualCursor = prev(NSMaxRange(selection))
                mode = .visual
                visualSelection = selection
            } else {
                clearPending()
                mode = .normal
            }
        } else if mode == .normal, selection.length > 0 {
            visualAnchor = selection.location
            visualCursor = prev(NSMaxRange(selection))
            mode = .visual
            visualSelection = selection
        }
        if mode == .normal {
            let caret = clampNormal(buffer.viSelection.location)
            if caret != buffer.viSelection.location { buffer.viSelection = NSRange(location: caret, length: 0) }
        }
    }

    private func clearPending() {
        let hadLeader = pendingLeader
        count = nil
        operatorCount = nil
        pendingOperator = nil
        pendingG = false
        pendingFind = nil
        pendingReplace = false
        pendingLeader = false
        pendingTextObject = nil
        if hadLeader { onLeaderCancel?() }
    }

    // MARK: Text objects

    /// `iw aw iW aW`, quotes (`i" a' i``), and brackets (`i( ab i[ a{ iB i<`) around `caret`.
    private func textObject(_ kind: Character, _ object: Character, at caret: Int) -> NSRange? {
        let inner = kind == "i"
        switch object {
        case "w", "W": return wordObject(inner: inner, big: object == "W", at: caret)
        case "\"", "'", "`": return quoteObject(String(object), inner: inner, at: caret)
        case "(", ")", "b": return bracketObject("(", ")", inner: inner, at: caret)
        case "[", "]": return bracketObject("[", "]", inner: inner, at: caret)
        case "{", "}", "B": return bracketObject("{", "}", inner: inner, at: caret)
        case "<", ">": return bracketObject("<", ">", inner: inner, at: caret)
        default: return nil
        }
    }

    private func wordObject(inner: Bool, big: Bool, at caret: Int) -> NSRange? {
        guard caret < text.length, !isNewline(caret) else { return nil }
        let kind = cls(caret, big: big)
        let start = lineStart(caret)
        let end = lineEnd(caret)
        var lo = caret
        while lo > start, cls(prev(lo), big: big) == kind { lo = prev(lo) }
        var hi = next(caret)
        while hi < end, cls(hi, big: big) == kind { hi = next(hi) }
        guard !inner else { return NSRange(location: lo, length: hi - lo) }
        // `aw` takes the blanks after the word, or before it when none follow.
        var trailing = hi
        while trailing < end, cls(trailing, big: big) == 0 { trailing = next(trailing) }
        if trailing > hi || kind == 0 { return NSRange(location: lo, length: trailing - lo) }
        while lo > start, cls(prev(lo), big: big) == 0 { lo = prev(lo) }
        return NSRange(location: lo, length: hi - lo)
    }

    private func quoteObject(_ quote: String, inner: Bool, at caret: Int) -> NSRange? {
        let start = lineStart(caret)
        let end = lineEnd(caret)
        var quotes: [Int] = []
        var position = start
        while position < end {
            if substring(at: position) == quote { quotes.append(position) }
            position = next(position)
        }
        // Quotes pair up from the line's start; the pair around the caret, else the next one.
        var pairs = stride(from: 0, to: quotes.count - 1, by: 2).map { (quotes[$0], quotes[$0 + 1]) }
        pairs = pairs.filter { $0.1 >= caret }
        guard let (open, close) = pairs.first else { return nil }
        if inner { return NSRange(location: open + 1, length: close - open - 1) }
        return NSRange(location: open, length: close + 1 - open)
    }

    private func bracketObject(_ openCharacter: Character, _ closeCharacter: Character, inner: Bool, at caret: Int) -> NSRange? {
        guard let open = openCharacter.utf16.first, let close = closeCharacter.utf16.first else { return nil }
        var depth = 0
        var lo = caret < text.length && text.character(at: caret) == open ? caret : -1
        if lo < 0 {
            // On a closing bracket the scan starts left of it, so it pairs with its own.
            var position = caret - 1
            while position >= 0 {
                let c = text.character(at: position)
                if c == close { depth += 1 }
                if c == open {
                    if depth == 0 { lo = position; break }
                    depth -= 1
                }
                position -= 1
            }
        }
        guard lo >= 0 else { return nil }
        depth = 0
        var hi = lo + 1
        while hi < text.length {
            let c = text.character(at: hi)
            if c == open { depth += 1 }
            if c == close {
                if depth == 0 { break }
                depth -= 1
            }
            hi += 1
        }
        guard hi < text.length else { return nil }
        if inner { return NSRange(location: lo + 1, length: hi - lo - 1) }
        return NSRange(location: lo, length: hi + 1 - lo)
    }

    // MARK: Text

    private func lineStart(_ i: Int) -> Int {
        let at = min(max(0, i), text.length)
        let found = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: at))
        return found.location == NSNotFound ? 0 : found.location + 1
    }

    private func lineEnd(_ i: Int) -> Int {
        let at = min(max(0, i), text.length)
        let found = text.range(of: "\n", range: NSRange(location: at, length: text.length - at))
        return found.location == NSNotFound ? text.length : found.location
    }

    private func next(_ i: Int) -> Int {
        i >= text.length ? text.length : NSMaxRange(text.rangeOfComposedCharacterSequence(at: i))
    }

    private func prev(_ i: Int) -> Int {
        i <= 0 ? 0 : text.rangeOfComposedCharacterSequence(at: min(i, text.length) - 1).location
    }

    /// Where normal mode's caret may sit on `i`'s line: on a character, never past the last.
    private func lastCharStart(_ i: Int) -> Int {
        let start = lineStart(i)
        let end = lineEnd(i)
        return end > start ? prev(end) : start
    }

    private func clampNormal(_ i: Int) -> Int {
        let at = min(max(0, i), text.length)
        return snap(min(at, lastCharStart(at)))
    }

    /// The start of the character holding `i`, never inside an emoji's surrogates.
    private func snap(_ i: Int) -> Int {
        i > 0 && i < text.length ? text.rangeOfComposedCharacterSequence(at: i).location : i
    }

    private func firstNonBlank(_ i: Int) -> Int {
        var position = lineStart(i)
        let end = lineEnd(i)
        while position < end, [32, 9].contains(text.character(at: position)) { position += 1 }
        return min(position, lastCharStart(i))
    }

    private func substring(at i: Int) -> String {
        guard i < text.length else { return "" }
        return text.substring(with: text.rangeOfComposedCharacterSequence(at: i))
    }

    /// 0 blank, 1 word (letters, digits, `_`), 2 punctuation; `big` words are any non-blank.
    private func cls(_ i: Int, big: Bool) -> Int {
        guard i < text.length else { return 0 }
        guard let scalar = substring(at: i).unicodeScalars.first else { return 0 }
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { return 0 }
        if big { return 1 }
        return scalar == "_" || CharacterSet.alphanumerics.contains(scalar) ? 1 : 2
    }

    private func isNewline(_ i: Int) -> Bool { i < text.length && text.character(at: i) == 10 }

    private func wordStart(from i: Int, big: Bool) -> Int {
        var position = i
        let kind = cls(position, big: big)
        if kind != 0 {
            while position < text.length, cls(position, big: big) == kind { position = next(position) }
        }
        while position < text.length, cls(position, big: big) == 0 {
            // An empty line counts as a word.
            if isNewline(position), isNewline(position + 1) { return position + 1 }
            position = next(position)
        }
        return position
    }

    private func wordEnd(from i: Int, big: Bool) -> Int {
        var position = next(i)
        while position < text.length, cls(position, big: big) == 0 { position = next(position) }
        guard position < text.length else { return max(i, prev(text.length)) }
        let kind = cls(position, big: big)
        while next(position) < text.length, cls(next(position), big: big) == kind { position = next(position) }
        return position
    }

    private func wordBack(from i: Int, big: Bool) -> Int {
        var position = prev(i)
        while position > 0, cls(position, big: big) == 0 {
            if isNewline(position), position > 0, isNewline(position - 1) { return position }
            position = prev(position)
        }
        let kind = cls(position, big: big)
        while position > 0, cls(prev(position), big: big) == kind { position = prev(position) }
        return position
    }
}
