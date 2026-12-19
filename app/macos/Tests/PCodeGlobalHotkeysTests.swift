import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeGlobalHotkeysTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeGlobalHotkeysTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private let boardKey = PCodeGlobalHotkey(shortcut: PCodeShortcut("b", [.command, .option, .control]), keyCode: 11)

    @Test func noneBoundByDefaultAndChangesRoundTrip() {
        let defaults = freshDefaults()
        let hotkeys = PCodeGlobalHotkeys(defaults: defaults, live: false)
        #expect(PCodeSurface.allCases.allSatisfy { hotkeys.hotkey(for: $0) == nil })

        hotkeys.set(boardKey, for: .board)
        #expect(PCodeGlobalHotkeys(defaults: defaults, live: false).hotkey(for: .board) == boardKey)

        hotkeys.set(nil, for: .board)
        #expect(PCodeGlobalHotkeys(defaults: defaults, live: false).hotkey(for: .board) == nil)
    }

    @Test func loadSkipsUnknownSpacesAndUnusableChords() throws {
        let defaults = freshDefaults()
        let plain = PCodeGlobalHotkey(shortcut: PCodeShortcut("b", []), keyCode: 11)
        let commandOnly = PCodeGlobalHotkey(shortcut: PCodeShortcut("c", .command), keyCode: 8)
        let raw = ["board": boardKey, "browser": plain, "sessions": commandOnly, "someday": boardKey]
        defaults.set(try JSONEncoder().encode(raw), forKey: PCodeGlobalHotkeys.defaultsKey)
        #expect(PCodeGlobalHotkeys.load(from: defaults) == [.board: boardKey])
    }

    @Test func conflictsListOtherSpacesOnTheSameChord() {
        let hotkeys = PCodeGlobalHotkeys(defaults: freshDefaults(), live: false)
        hotkeys.set(boardKey, for: .board)
        #expect(hotkeys.conflicts(for: .board).isEmpty)
        hotkeys.set(boardKey, for: .sessions)
        #expect(hotkeys.conflicts(for: .board) == [.sessions])
        #expect(hotkeys.conflicts(for: .browser).isEmpty)
    }

    @Test func safetyNeedsTwoOfCommandOptionControl() {
        #expect(boardKey.isSafe)
        #expect(PCodeGlobalHotkey(shortcut: PCodeShortcut("1", [.command, .control]), keyCode: 18).isSafe)
        #expect(!PCodeGlobalHotkey(shortcut: PCodeShortcut("c", [.command, .shift]), keyCode: 8).isSafe)
        #expect(!PCodeGlobalHotkey(shortcut: PCodeShortcut("c", .control), keyCode: 8).isSafe)
    }

    /// Carbon binds the physical key, so Return and keypad Enter don't clash.
    @Test func conflictsCompareKeyCodes() {
        let hotkeys = PCodeGlobalHotkeys(defaults: freshDefaults(), live: false)
        let mods: NSEvent.ModifierFlags = [.command, .control]
        hotkeys.set(PCodeGlobalHotkey(shortcut: PCodeShortcut(PCodeShortcut.returnKey, mods), keyCode: 36), for: .board)
        hotkeys.set(PCodeGlobalHotkey(shortcut: PCodeShortcut(PCodeShortcut.returnKey, mods), keyCode: 76), for: .browser)
        #expect(hotkeys.conflicts(for: .board).isEmpty)
    }

    @Test func carbonModifiersAndIDsMap() {
        let mods = boardKey.carbonModifiers
        #expect(mods == UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey))
        #expect(PCodeGlobalHotkeys.space(forID: 4) == .terminal)
        for space in PCodeSurface.allCases {
            #expect(PCodeGlobalHotkeys.space(forID: PCodeGlobalHotkeys.id(for: space)) == space)
        }
        #expect(PCodeGlobalHotkeys.space(forID: 0) == nil)
        #expect(PCodeGlobalHotkeys.space(forID: 99) == nil)
    }
}
