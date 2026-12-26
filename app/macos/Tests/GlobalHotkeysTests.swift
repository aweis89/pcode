import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import Pcode

@MainActor
struct GlobalHotkeysTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeGlobalHotkeysTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private let boardKey = GlobalHotkey(shortcut: Shortcut("b", [.command, .option, .control]), keyCode: 11)

    @Test func noneBoundByDefaultAndChangesRoundTrip() {
        let defaults = freshDefaults()
        let hotkeys = GlobalHotkeys(defaults: defaults, live: false)
        #expect(WorkspaceSurface.allCases.allSatisfy { hotkeys.hotkey(for: $0) == nil })

        hotkeys.set(boardKey, for: .board)
        #expect(GlobalHotkeys(defaults: defaults, live: false).hotkey(for: .board) == boardKey)

        hotkeys.set(nil, for: .board)
        #expect(GlobalHotkeys(defaults: defaults, live: false).hotkey(for: .board) == nil)
    }

    @Test func loadSkipsUnknownSpacesAndUnusableChords() throws {
        let defaults = freshDefaults()
        let plain = GlobalHotkey(shortcut: Shortcut("b", []), keyCode: 11)
        let commandOnly = GlobalHotkey(shortcut: Shortcut("c", .command), keyCode: 8)
        let raw = ["board": boardKey, "browser": plain, "sessions": commandOnly, "someday": boardKey]
        defaults.set(try JSONEncoder().encode(raw), forKey: GlobalHotkeys.defaultsKey)
        #expect(GlobalHotkeys.load(from: defaults) == [.board: boardKey])
    }

    @Test func conflictsListOtherSpacesOnTheSameChord() {
        let hotkeys = GlobalHotkeys(defaults: freshDefaults(), live: false)
        hotkeys.set(boardKey, for: .board)
        #expect(hotkeys.conflicts(for: .board).isEmpty)
        hotkeys.set(boardKey, for: .sessions)
        #expect(hotkeys.conflicts(for: .board) == [.sessions])
        #expect(hotkeys.conflicts(for: .terminal).isEmpty)
    }

    @Test func safetyNeedsTwoOfCommandOptionControl() {
        #expect(boardKey.isSafe)
        #expect(GlobalHotkey(shortcut: Shortcut("1", [.command, .control]), keyCode: 18).isSafe)
        #expect(!GlobalHotkey(shortcut: Shortcut("c", [.command, .shift]), keyCode: 8).isSafe)
        #expect(!GlobalHotkey(shortcut: Shortcut("c", .control), keyCode: 8).isSafe)
    }

    /// Carbon binds the physical key, so Return and keypad Enter don't clash.
    @Test func conflictsCompareKeyCodes() {
        let hotkeys = GlobalHotkeys(defaults: freshDefaults(), live: false)
        let mods: NSEvent.ModifierFlags = [.command, .control]
        hotkeys.set(GlobalHotkey(shortcut: Shortcut(Shortcut.returnKey, mods), keyCode: 36), for: .board)
        hotkeys.set(GlobalHotkey(shortcut: Shortcut(Shortcut.returnKey, mods), keyCode: 76), for: .terminal)
        #expect(hotkeys.conflicts(for: .board).isEmpty)
    }

    @Test func carbonModifiersAndIDsMap() {
        let mods = boardKey.carbonModifiers
        #expect(mods == UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey))
        #expect(GlobalHotkeys.space(forID: 4) == .terminal)
        for space in WorkspaceSurface.allCases {
            #expect(GlobalHotkeys.space(forID: GlobalHotkeys.id(for: space)) == space)
        }
        #expect(GlobalHotkeys.space(forID: 0) == nil)
        #expect(GlobalHotkeys.space(forID: 99) == nil)
    }
}
