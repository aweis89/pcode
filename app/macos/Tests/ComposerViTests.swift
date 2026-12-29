import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// A plain string the vi engine edits, with a one-level-per-change undo stack.
private final class FakeViBuffer: ViBuffer {
    var string: String
    var viSelection: NSRange
    var undo: [(String, NSRange)] = []
    var redo: [(String, NSRange)] = []
    var rowMoves = true
    private var depth = 0

    init(_ text: String, caret: Int = 0) {
        string = text
        viSelection = NSRange(location: caret, length: 0)
    }

    var viText: NSString { string as NSString }

    func viReplace(_ range: NSRange, with text: String) {
        if depth == 0 { undo.append((string, viSelection)) }
        string = (string as NSString).replacingCharacters(in: range, with: text)
        viSelection = NSRange(location: range.location + (text as NSString).length, length: 0)
    }

    func viBeginChange() {
        if depth == 0 { undo.append((string, viSelection)) }
        depth += 1
    }

    func viEndChange() { depth -= 1 }

    func viDeleteBackward() {
        let caret = viSelection.location
        guard caret > 0 else { return }
        let range = (string as NSString).rangeOfComposedCharacterSequence(at: caret - 1)
        string = (string as NSString).replacingCharacters(in: range, with: "")
        viSelection = NSRange(location: range.location, length: 0)
    }

    func viUndo() {
        guard let (text, selection) = undo.popLast() else { return }
        redo.append((string, viSelection))
        string = text
        viSelection = selection
    }

    func viRedo() {
        guard let (text, selection) = redo.popLast() else { return }
        undo.append((string, viSelection))
        string = text
        viSelection = selection
    }

    /// Logical lines stand in for wrapped rows.
    func viMoveRow(_ delta: Int) -> Bool {
        let text = viText
        let caret = viSelection.location
        let lineStart = text.lineRange(for: NSRange(location: caret, length: 0)).location
        if delta < 0 {
            guard lineStart > 0 else { return false }
            let previous = text.lineRange(for: NSRange(location: lineStart - 1, length: 0))
            viSelection = NSRange(location: min(previous.location + caret - lineStart, lineStart - 1), length: 0)
        } else {
            let line = text.lineRange(for: NSRange(location: caret, length: 0))
            guard NSMaxRange(line) < text.length || (NSMaxRange(line) == text.length && string.hasSuffix("\n")) else {
                return false
            }
            viSelection = NSRange(location: min(NSMaxRange(line) + caret - lineStart, text.length), length: 0)
        }
        return true
    }
}

struct ComposerViTests {
    private func engine(
        leader: String? = nil, escape: String? = nil, wrappedRows: Bool = false
    ) -> ViEngine {
        ViEngine(settings: ViSettings(
            enabled: true, leader: leader, escapeSequence: escape, wrappedRows: wrappedRows))
    }

    /// Escape to normal mode, then type `keys` one character at a time.
    @discardableResult
    private func type(
        _ keys: String, _ vi: ViEngine, _ buffer: FakeViBuffer, now: TimeInterval = 0
    ) -> [ViEngine.Outcome] {
        keys.map { vi.handle(ViKey(text: String($0)), in: buffer, now: now) }
    }

    private func normal(_ text: String, caret: Int = 0, _ vi: ViEngine? = nil) -> (ViEngine, FakeViBuffer) {
        let vi = vi ?? engine()
        let buffer = FakeViBuffer(text, caret: caret)
        _ = vi.handle(.escape(), in: buffer)
        buffer.viSelection = NSRange(location: caret, length: 0)
        return (vi, buffer)
    }

    @Test func settingsFollowThePreferences() {
        let settings = ViSettings(preferences: [
            "editing_mode": "vi", "vi_key_prefix": "<space>", "vi_escape_sequence": "jk", "vi_wrapped_rows": "off",
        ])
        #expect(settings == ViSettings(enabled: true, leader: " ", escapeSequence: "jk", wrappedRows: false))
        let defaults = ViSettings(preferences: [:])
        #expect(!defaults.enabled)
        #expect(defaults.leader == nil)
        #expect(defaults.escapeSequence == nil)
        #expect(defaults.wrappedRows)
        #expect(ViSettings.leader(",") == ",")
        #expect(ViSettings.leader("off") == nil)
        #expect(ViSettings.leader("ab") == nil)
    }

    @Test func settingsRoundTripThroughPreferences() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vi-prefs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["PCODE_CONFIG_DIR": dir.path]
        Preferences.set("theme", value: "dark", environment: env)
        let chosen = ViSettings(enabled: true, leader: " ", escapeSequence: "jk", wrappedRows: false)
        chosen.save(over: ViSettings(), environment: env)
        let prefs = Preferences.load(environment: env)
        #expect(prefs["editing_mode"] as? String == "vi")
        #expect(prefs["vi_key_prefix"] as? String == "<space>")
        #expect(prefs["vi_escape_sequence"] as? String == "jk")
        #expect(prefs["vi_wrapped_rows"] as? String == "off")
        #expect(prefs["theme"] as? String == "dark")
        #expect(ViSettings(preferences: prefs) == chosen)
        // Back to the defaults: the keys are unset, as `pcode config unset` leaves them.
        ViSettings().save(over: chosen, environment: env)
        let reset = Preferences.load(environment: env)
        #expect(Set(reset.keys) == ["theme"])
    }

    @Test func escapeSequenceValidation() {
        #expect(ViSettings.isValidEscapeSequence("jj"))
        #expect(!ViSettings.isValidEscapeSequence(""))
        #expect(!ViSettings.isValidEscapeSequence("j j"))
        #expect(!ViSettings.isValidEscapeSequence("escape"))
        // What Python's isprintable() refuses, the app refuses too.
        #expect(!ViSettings.isValidEscapeSequence("j\u{E0A0}"))
        #expect(ViSettings.leader("é") == "é")
        #expect(ViSettings.leader("e\u{301}") == nil)
        #expect(ViSettings.leader("👍🏽") == nil)
        #expect(ViSettings.leader("\u{E0A0}") == nil)
    }

    @Test func leaderBindingsLayerUserOverrides() {
        let merged = ViLeaderBindings.merged(["s": "/compact", "q": NSNull(), "x": "@model", "bad": 3])
        #expect(merged["s"] == "/compact")
        #expect(merged["q"] == nil)
        #expect(merged["x"] == "@model")
        #expect(merged["bad"] == nil)
        #expect(merged["l"] == "@model")
        #expect(ViLeaderBindings.hint(["s": "@send-mode", "t": "@thinking", "z": "/show-edits"])
            == "s send mode · z /show-edits")
    }

    @Test func escapeLeavesInsertModeOneCharacterBack() {
        let vi = engine()
        let buffer = FakeViBuffer("hello", caret: 5)
        #expect(vi.handle(.escape(), in: buffer) == .handled)
        #expect(vi.mode == .normal)
        #expect(buffer.viSelection.location == 4)
    }

    @Test func insertModePassesKeysThrough() {
        let vi = engine()
        let buffer = FakeViBuffer("")
        #expect(type("dd", vi, buffer) == [.pass, .pass])
        #expect(vi.mode == .insert)
    }

    @Test func escapeSequenceTakesBackItsFirstKey() {
        let vi = engine(escape: "jj")
        let buffer = FakeViBuffer("hi", caret: 2)
        // The first j is typed (the text view inserts it); the second finishes the sequence.
        #expect(vi.handle(ViKey(text: "j"), in: buffer, now: 0) == .pass)
        buffer.viReplace(NSRange(location: 2, length: 0), with: "j")
        #expect(vi.handle(ViKey(text: "j"), in: buffer, now: 0.2) == .handled)
        #expect(buffer.string == "hi")
        #expect(vi.mode == .normal)
        #expect(buffer.viSelection.location == 1)
    }

    @Test func slowEscapeSequenceIsJustTyping() {
        let vi = engine(escape: "jj")
        let buffer = FakeViBuffer("", caret: 0)
        #expect(vi.handle(ViKey(text: "j"), in: buffer, now: 0) == .pass)
        buffer.viReplace(NSRange(location: 0, length: 0), with: "j")
        #expect(vi.handle(ViKey(text: "j"), in: buffer, now: 5) == .pass)
        #expect(vi.mode == .insert)
    }

    @Test func wordMotions() {
        let (vi, buffer) = normal("one two.three  four")
        type("w", vi, buffer)
        #expect(buffer.viSelection.location == 4)
        type("w", vi, buffer)
        #expect(buffer.viSelection.location == 7)
        type("W", vi, buffer)
        #expect(buffer.viSelection.location == 15)
        type("b", vi, buffer)
        #expect(buffer.viSelection.location == 8)
        type("e", vi, buffer)
        #expect(buffer.viSelection.location == 12)
        type("0", vi, buffer)
        #expect(buffer.viSelection.location == 0)
        type("$", vi, buffer)
        #expect(buffer.viSelection.location == 18)
    }

    @Test func countsRepeatMotions() {
        let (vi, buffer) = normal("a b c d e")
        type("3w", vi, buffer)
        #expect(buffer.viSelection.location == 6)
        type("2h", vi, buffer)
        #expect(buffer.viSelection.location == 4)
    }

    @Test func findMotionsAndRepeat() {
        let (vi, buffer) = normal("a,b,c,d")
        type("f,", vi, buffer)
        #expect(buffer.viSelection.location == 1)
        type(";", vi, buffer)
        #expect(buffer.viSelection.location == 3)
        type(",", vi, buffer)
        #expect(buffer.viSelection.location == 1)
        type("tc", vi, buffer)
        #expect(buffer.viSelection.location == 3)
        type("Fa", vi, buffer)
        #expect(buffer.viSelection.location == 0)
    }

    @Test func deleteWordAndLine() {
        let (vi, buffer) = normal("one two three")
        type("dw", vi, buffer)
        #expect(buffer.string == "two three")
        type("d$", vi, buffer)
        #expect(buffer.string == "")
        let (vi2, lines) = normal("a\nb\nc", caret: 2)
        type("dd", vi2, lines)
        #expect(lines.string == "a\nc")
        #expect(lines.viSelection.location == 2)
        type("dd", vi2, lines)
        #expect(lines.string == "a")
    }

    @Test func dwOnTheLastWordKeepsTheNewline() {
        let (vi, buffer) = normal("one\ntwo")
        type("dw", vi, buffer)
        #expect(buffer.string == "\ntwo")
    }

    @Test func changeWordEntersInsertMode() {
        let (vi, buffer) = normal("one two")
        type("cw", vi, buffer)
        #expect(buffer.string == " two")
        #expect(vi.mode == .insert)
        #expect(buffer.viSelection.location == 0)
    }

    @Test func textObjects() {
        let (vi, buffer) = normal("say \"hello there\" now", caret: 7)
        type("ci\"", vi, buffer)
        #expect(buffer.string == "say \"\" now")
        #expect(vi.mode == .insert)
        let (vi2, parens) = normal("f(a, (b), c)", caret: 3)
        type("da(", vi2, parens)
        #expect(parens.string == "f")
        let (vi3, words) = normal("one two three", caret: 5)
        type("diw", vi3, words)
        #expect(words.string == "one  three")
        let (vi4, around) = normal("one two three", caret: 5)
        type("daw", vi4, around)
        #expect(around.string == "one three")
    }

    @Test func yankAndPaste() {
        let (vi, buffer) = normal("ab")
        type("yl", vi, buffer)
        type("p", vi, buffer)
        #expect(buffer.string == "aab")
        let (vi2, lines) = normal("one\ntwo")
        type("yyjp", vi2, lines)
        #expect(lines.string == "one\ntwo\none")
        #expect(lines.viSelection.location == 8)
        type("P", vi2, lines)
        #expect(lines.string == "one\ntwo\none\none")
    }

    @Test func xReplaceToggleAndJoin() {
        let (vi, buffer) = normal("abc\n  def")
        type("x", vi, buffer)
        #expect(buffer.string == "bc\n  def")
        type("rz", vi, buffer)
        #expect(buffer.string == "zc\n  def")
        type("~", vi, buffer)
        #expect(buffer.string == "Zc\n  def")
        type("J", vi, buffer)
        #expect(buffer.string == "Zc def")
    }

    @Test func insertCommands() {
        let (vi, buffer) = normal("mid", caret: 1)
        type("A", vi, buffer)
        #expect(vi.mode == .insert)
        #expect(buffer.viSelection.location == 3)
        let (vi2, open) = normal("a\nb")
        type("o", vi2, open)
        #expect(open.string == "a\n\nb")
        #expect(open.viSelection.location == 2)
        #expect(vi2.mode == .insert)
    }

    @Test func undoAndRedo() {
        let (vi, buffer) = normal("one two")
        type("dw", vi, buffer)
        #expect(buffer.string == "two")
        type("u", vi, buffer)
        #expect(buffer.string == "one two")
        _ = vi.handle(ViKey(text: "r", modifiers: .control), in: buffer)
        #expect(buffer.string == "two")
    }

    @Test func visualModeDeletesAndYanks() {
        let (vi, buffer) = normal("hello world")
        type("vee", vi, buffer)
        #expect(vi.mode == .visual)
        #expect(buffer.viSelection == NSRange(location: 0, length: 11))
        type("d", vi, buffer)
        #expect(buffer.string == "")
        #expect(vi.mode == .normal)
        let (vi2, lines) = normal("a\nb\nc")
        type("Vjd", vi2, lines)
        #expect(lines.string == "c")
    }

    @Test func mouseSelectionInNormalModeActsAsVisual() {
        let (vi, buffer) = normal("hello world")
        buffer.viSelection = NSRange(location: 0, length: 5)
        type("d", vi, buffer)
        #expect(buffer.string == " world")
    }

    @Test func jAndKMoveLinesThenRecallHistory() {
        let (vi, buffer) = normal("ab\ncd", caret: 1)
        #expect(type("j", vi, buffer) == [.handled])
        #expect(buffer.viSelection.location == 4)
        #expect(type("j", vi, buffer) == [.action(.historyNext)])
        type("k", vi, buffer)
        #expect(type("k", vi, buffer) == [.action(.historyPrevious)])
    }

    @Test func wrappedRowsUseTheTextViewsRows() {
        let (vi, buffer) = normal("ab\ncd", caret: 0, engine(wrappedRows: true))
        #expect(type("j", vi, buffer) == [.handled])
        #expect(buffer.viSelection.location == 3)
        #expect(type("j", vi, buffer) == [.action(.historyNext)])
    }

    @Test func leaderWaitsForTheNextKey() {
        let (vi, buffer) = normal("text", caret: 0, engine(leader: " "))
        #expect(type(" ", vi, buffer) == [.leaderPending])
        #expect(type("s", vi, buffer) == [.leader("s")])
        // The leader again (or Ctrl+C) dismisses it.
        #expect(type("  ", vi, buffer) == [.leaderPending, .handled])
        #expect(type("l", vi, buffer) == [.handled])
        #expect(type(" ", vi, buffer) == [.leaderPending])
        #expect(vi.handle(ViKey(text: "c", modifiers: .control), in: buffer) == .handled)
        #expect(!vi.isPending)
        // Not a leader in insert mode.
        type("i", vi, buffer)
        #expect(type(" ", vi, buffer) == [.pass])
    }

    @Test func escapeInNormalModeIsTheComposersOnceNothingIsPending() {
        let (vi, buffer) = normal("text")
        type("d", vi, buffer)
        #expect(vi.handle(.escape(), in: buffer) == .handled)
        #expect(vi.handle(.escape(), in: buffer) == .pass)
    }

    @Test func returnAndCommandKeysPassThrough() {
        let (vi, buffer) = normal("text")
        #expect(vi.handle(ViKey(text: "\r", keyCode: 36), in: buffer) == .pass)
        #expect(vi.handle(ViKey(text: "v", modifiers: .command), in: buffer) == .pass)
        #expect(vi.handle(ViKey(text: "c", modifiers: .control), in: buffer) == .pass)
    }

    @Test func openLineBelowTheLastLine() {
        let (vi, buffer) = normal("abc")
        type("o", vi, buffer)
        #expect(buffer.string == "abc\n")
        #expect(buffer.viSelection.location == 4)
    }

    @Test func bracketObjectFromTheClosingBracket() {
        let (vi, buffer) = normal("(abc)", caret: 4)
        type("di)", vi, buffer)
        #expect(buffer.string == "()")
        let (vi2, nested) = normal("f(a(b)c)", caret: 5)
        type("di)", vi2, nested)
        #expect(nested.string == "f(a()c)")
    }

    @Test func dwBeforeAnIndentedLineKeepsIt() {
        let (vi, buffer) = normal("one\n  two")
        type("dw", vi, buffer)
        #expect(buffer.string == "\n  two")
    }

    @Test func lineMovesNeverSplitAnEmoji() {
        let (vi, buffer) = normal("ab\n😀😀", caret: 1)
        type("jx", vi, buffer)
        #expect(buffer.string == "ab\n😀")
    }

    @Test func pendingCommandsNeverSendOrComplete() {
        let (vi, buffer) = normal("text", caret: 0, engine(leader: " "))
        let enter = ViKey(text: "\r", keyCode: 36)
        let tab = ViKey(text: "\t", keyCode: 48)
        type(" ", vi, buffer)
        #expect(vi.handle(enter, in: buffer) == .handled)
        type("d", vi, buffer)
        #expect(vi.handle(tab, in: buffer) == .handled)
        #expect(!vi.isPending)
        #expect(vi.handle(tab, in: buffer) == .handled)
        type("r", vi, buffer)
        #expect(vi.handle(enter, in: buffer) == .handled)
        #expect(buffer.string == "\next")
    }

    @Test func ctrlBracketIsEscape() {
        let vi = engine()
        let buffer = FakeViBuffer("ab", caret: 2)
        #expect(vi.handle(ViKey(text: "[", modifiers: .control), in: buffer) == .handled)
        #expect(vi.mode == .normal)
    }

    @Test func resetReturnsToInsertMode() {
        let (vi, _) = normal("text")
        vi.reset()
        #expect(vi.mode == .insert)
    }

    @Test func ctrlCCancelsPendingLeaderAndOperatorsBeforePassingThrough() {
        let ctrlC = ViKey(text: "c", modifiers: .control)
        let (vi, buffer) = normal("hello world", caret: 0, engine(leader: " "))

        var leaderCancelled = 0
        vi.onLeaderCancel = { leaderCancelled += 1 }

        // Pending leader is dismissed by Ctrl+C without passing through.
        #expect(type(" ", vi, buffer) == [.leaderPending])
        #expect(vi.isPending)
        #expect(vi.handle(ctrlC, in: buffer) == .handled)
        #expect(!vi.isPending)
        #expect(leaderCancelled == 1)

        // Pending operator (`d`) and pending count (`2`) are also cancelled by Ctrl+C.
        #expect(type("d", vi, buffer) == [.handled])
        #expect(vi.isPending)
        #expect(vi.handle(ctrlC, in: buffer) == .handled)
        #expect(!vi.isPending)
        #expect(leaderCancelled == 1)

        #expect(type("2", vi, buffer) == [.handled])
        #expect(vi.isPending)
        #expect(vi.handle(ctrlC, in: buffer) == .handled)
        #expect(!vi.isPending)

        // Once nothing is pending, Ctrl+C passes through to the composer.
        #expect(vi.handle(ctrlC, in: buffer) == .pass)
    }

    @Test @MainActor func performKeyEquivalentCtrlCCancelsPendingLeaderWithoutClearingDraft() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef",
            existingHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = session.editor
        let textView = editor.textView
        window.contentView = editor
        window.makeFirstResponder(textView)

        textView.configureVi(ViSettings(enabled: true, leader: " "))
        session.replaceText(with: "keep this draft")

        let esc = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49))
        let ctrlC = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .control,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{03}", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8))
        let dKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "d", charactersIgnoringModifiers: "d",
            isARepeat: false, keyCode: 2))

        textView.keyDown(with: esc)
        #expect(textView.vi?.mode == .normal)

        // Start leader sequence, then press Ctrl+C via performKeyEquivalent: draft must survive.
        textView.keyDown(with: space)
        #expect(textView.vi?.isPending == true)
        #expect(session.toast?.hasPrefix("Leader:") == true)

        #expect(textView.performKeyEquivalent(with: ctrlC))
        #expect(textView.vi?.isPending == false)
        #expect(textView.string == "keep this draft")
        #expect(session.toast == nil)

        // Pending operator (`d`) + Ctrl+C cancels operator without discarding the draft.
        textView.keyDown(with: dKey)
        #expect(textView.vi?.isPending == true)
        #expect(textView.performKeyEquivalent(with: ctrlC))
        #expect(textView.vi?.isPending == false)
        #expect(textView.string == "keep this draft")

        // A second Ctrl+C with nothing pending clears the draft as usual.
        #expect(textView.performKeyEquivalent(with: ctrlC))
        #expect(textView.string.isEmpty)
    }

    @Test @MainActor func viModeBadgeTracksLiveComposerModeWithConstantWidth() throws {
        #expect(ViEngine.Mode.insert.badgeLabel == "INSERT")
        #expect(ViEngine.Mode.normal.badgeLabel == "NORMAL")
        #expect(ViEngine.Mode.visual.badgeLabel == "VISUAL")
        #expect(ViEngine.Mode.visualLine.badgeLabel == "V-LINE")

        // Every mode badge has identical rendered width so switching modes never shifts layout.
        let widths = [ViEngine.Mode.insert, .normal, .visual, .visualLine].map { mode in
            NSHostingView(rootView: ComposerViModeBadge(
                mode: mode, accent: .systemBlue, isDark: true)).fittingSize.width
        }
        for width in widths {
            #expect(abs(width - widths[0]) <= 0.5, "Expected constant badge width, got \(widths)")
        }

        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef",
            existingHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }
        let textView = session.editor.textView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = session.editor

        textView.configureVi(ViSettings(enabled: false))
        #expect(session.viMode == nil)

        textView.configureVi(ViSettings(enabled: true))
        #expect(session.viMode == .insert)

        session.replaceText(with: "hello")
        let esc = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        let vKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "v", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9))
        let shiftV = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "V", charactersIgnoringModifiers: "V",
            isARepeat: false, keyCode: 9))
        let iKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "i", charactersIgnoringModifiers: "i",
            isARepeat: false, keyCode: 34))

        textView.keyDown(with: esc)
        #expect(session.viMode == .normal)
        textView.keyDown(with: vKey)
        #expect(session.viMode == .visual)
        textView.keyDown(with: shiftV)
        #expect(session.viMode == .visualLine)
        textView.keyDown(with: esc)
        #expect(session.viMode == .normal)
        textView.keyDown(with: iKey)
        #expect(session.viMode == .insert)

        textView.configureVi(ViSettings(enabled: false))
        #expect(session.viMode == nil)
    }
}
