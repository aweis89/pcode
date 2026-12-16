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
        #expect(PCodeSpace.allCases.allSatisfy { hotkeys.hotkey(for: $0) == nil })

        hotkeys.set(boardKey, for: .board)
        #expect(PCodeGlobalHotkeys(defaults: defaults, live: false).hotkey(for: .board) == boardKey)

        hotkeys.set(nil, for: .board)
        #expect(PCodeGlobalHotkeys(defaults: defaults, live: false).hotkey(for: .board) == nil)
    }

    @Test func loadSkipsUnknownSpacesAndUnusableChords() throws {
        let defaults = freshDefaults()
        let plain = PCodeGlobalHotkey(shortcut: PCodeShortcut("b", []), keyCode: 11)
        let raw = ["board": boardKey, "browser": plain, "someday": boardKey]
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

    @Test func carbonModifiersAndIDsMap() {
        let mods = boardKey.carbonModifiers
        #expect(mods == UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey))
        for space in PCodeSpace.allCases {
            #expect(PCodeGlobalHotkeys.space(forID: PCodeGlobalHotkeys.id(for: space)) == space)
        }
        #expect(PCodeGlobalHotkeys.space(forID: 0) == nil)
        #expect(PCodeGlobalHotkeys.space(forID: 99) == nil)
    }
}
