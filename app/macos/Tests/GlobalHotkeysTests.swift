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

    @Test func noSpaceIsBoundByDefaultAndChangesRoundTrip() {
        let defaults = freshDefaults()
        let hotkeys = GlobalHotkeys(defaults: defaults, live: false)
        #expect(WorkspaceSurface.allCases.allSatisfy { hotkeys.hotkey(for: .space($0)) == nil })

        hotkeys.set(boardKey, for: .space(.board))
        #expect(GlobalHotkeys(defaults: defaults, live: false).hotkey(for: .space(.board)) == boardKey)

        hotkeys.set(nil, for: .space(.board))
        #expect(GlobalHotkeys(defaults: defaults, live: false).hotkey(for: .space(.board)) == nil)
    }

    /// It has keys from the start, since it is only registered while a question waits.
    @Test func theQuestionHotkeyHasADefaultThatCanBeRemoved() {
        let defaults = freshDefaults()
        let hotkeys = GlobalHotkeys(defaults: defaults, live: false)
        #expect(hotkeys.hotkey(for: .question)?.shortcut.label == "⌥⌘↩")
        #expect(hotkeys.hotkey(for: .question)?.isSafe == true)
        hotkeys.set(nil, for: .question)
        #expect(GlobalHotkeys(defaults: defaults, live: false).hotkey(for: .question) == nil)
        hotkeys.set(boardKey, for: .question)
        #expect(GlobalHotkeys(defaults: defaults, live: false).hotkey(for: .question) == boardKey)
    }

    @Test func loadSkipsUnknownSpacesAndUnusableChords() throws {
        let defaults = freshDefaults()
        let plain = GlobalHotkey(shortcut: Shortcut("b", []), keyCode: 11)
        let commandOnly = GlobalHotkey(shortcut: Shortcut("c", .command), keyCode: 8)
        let raw = ["board": boardKey, "browser": plain, "sessions": commandOnly, "someday": boardKey]
        defaults.set(try JSONEncoder().encode(raw), forKey: GlobalHotkeys.defaultsKey)
        #expect(GlobalHotkeys.load(from: defaults) == [
            .space(.board): boardKey, .question: GlobalAction.question.defaultHotkey,
        ])
    }

    @Test func conflictsListOtherSpacesOnTheSameChord() {
        let hotkeys = GlobalHotkeys(defaults: freshDefaults(), live: false)
        hotkeys.set(boardKey, for: .space(.board))
        #expect(hotkeys.conflicts(for: .space(.board)).isEmpty)
        hotkeys.set(boardKey, for: .space(.sessions))
        #expect(hotkeys.conflicts(for: .space(.board)) == [.space(.sessions)])
        #expect(hotkeys.conflicts(for: .space(.terminal)).isEmpty)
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
        hotkeys.set(GlobalHotkey(shortcut: Shortcut(Shortcut.returnKey, mods), keyCode: 36), for: .space(.board))
        hotkeys.set(GlobalHotkey(shortcut: Shortcut(Shortcut.returnKey, mods), keyCode: 76), for: .space(.terminal))
        #expect(hotkeys.conflicts(for: .space(.board)).isEmpty)
    }

    @Test func carbonModifiersAndIDsMap() {
        let mods = boardKey.carbonModifiers
        #expect(mods == UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey))
        for action in GlobalAction.allCases {
            #expect(GlobalHotkeys.action(forID: GlobalHotkeys.id(for: action)) == action)
        }
        #expect(GlobalHotkeys.action(forID: 0) == nil)
        #expect(GlobalHotkeys.action(forID: 99) == nil)
    }
}
