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

    @Test func theScreenshotHotkeyIsMacOSsOwnWithOption() throws {
        let hotkey = try #require(GlobalAction.screenshot.defaultHotkey)
        #expect(hotkey.shortcut.label == "⌥⇧⌘4" && hotkey.isSafe)
        #expect(Int(hotkey.keyCode) == kVK_ANSI_4)
        #expect(ShortcutAction.allCases.allSatisfy { $0.defaultShortcut != hotkey.shortcut })
    }

    @Test func loadSkipsUnknownSpacesAndUnusableChords() throws {
        let defaults = freshDefaults()
        let plain = GlobalHotkey(shortcut: Shortcut("b", []), keyCode: 11)
        let commandOnly = GlobalHotkey(shortcut: Shortcut("c", .command), keyCode: 8)
        let raw = ["board": boardKey, "browser": plain, "sessions": commandOnly, "someday": boardKey]
        defaults.set(try JSONEncoder().encode(raw), forKey: GlobalHotkeys.defaultsKey)
        #expect(GlobalHotkeys.load(from: defaults) == [
            .space(.board): boardKey, .question: GlobalAction.question.defaultHotkey,
            .screenshot: GlobalAction.screenshot.defaultHotkey,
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

    @Test func resetAllRestoresDefaultsAndClearsCustomizations() {
        let defaults = freshDefaults()
        let hotkeys = GlobalHotkeys(defaults: defaults, live: false)
        #expect(!hotkeys.hasCustomizations)

        hotkeys.set(boardKey, for: .space(.board))
        hotkeys.set(nil, for: .question)
        #expect(hotkeys.hasCustomizations)
        #expect(hotkeys.isCustomized(.space(.board)))
        #expect(hotkeys.isCustomized(.question))

        hotkeys.reset(.space(.board))
        #expect(!hotkeys.isCustomized(.space(.board)))
        #expect(hotkeys.hasCustomizations)

        hotkeys.resetAll()
        #expect(!hotkeys.hasCustomizations)
        #expect(hotkeys.hotkey(for: .space(.board)) == nil)
        #expect(hotkeys.hotkey(for: .question) == GlobalAction.question.defaultHotkey)

        let reloaded = GlobalHotkeys(defaults: defaults, live: false)
        #expect(!reloaded.hasCustomizations)
        #expect(reloaded.hotkey(for: .question) == GlobalAction.question.defaultHotkey)
    }

    @Test func shortcutsResetCoversAppGlobalAndQuickKeys() throws {
        let defaults = freshDefaults()
        let shortcuts = ShortcutStore(defaults: defaults)
        let globals = GlobalHotkeys(defaults: defaults, live: false)
        let quickKeys = QuickKeysStore(defaults: defaults)

        #expect(!ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))

        // Only Quick Keys modified enables reset.
        quickKeys.trigger = .option
        #expect(ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))
        ShortcutsSettingsPane.resetAll(store: shortcuts, globals: globals, quickKeys: quickKeys)
        #expect(quickKeys.trigger == .control)
        #expect(!ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))

        // Only Global hotkeys modified enables reset.
        globals.set(boardKey, for: .space(.board))
        #expect(ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))
        ShortcutsSettingsPane.resetAll(store: shortcuts, globals: globals, quickKeys: quickKeys)
        #expect(globals.hotkey(for: .space(.board)) == nil)
        #expect(!ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))

        // All three modified together reset in one action.
        shortcuts.set(nil, for: .openInEditor)
        globals.set(boardKey, for: .space(.terminal))
        globals.set(nil, for: .question)
        quickKeys.delay = 1.0
        quickKeys.showsHints = false
        let binding = try #require(QuickKeyMap.defaults.first { $0.id == "sessions.y" })
        #expect(quickKeys.set("~", for: binding) == nil)
        #expect(ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))

        ShortcutsSettingsPane.resetAll(store: shortcuts, globals: globals, quickKeys: quickKeys)
        #expect(shortcuts.overrides.isEmpty)
        #expect(!globals.hasCustomizations)
        #expect(globals.hotkey(for: .question) == GlobalAction.question.defaultHotkey)
        #expect(!quickKeys.hasCustomizations)
        #expect(quickKeys.delay == QuickKeysStore.defaultDelay)
        #expect(quickKeys.showsHints)
        #expect(quickKeys.map.overrides.isEmpty)
        #expect(!ShortcutsSettingsPane.hasCustomizations(store: shortcuts, globals: globals, quickKeys: quickKeys))
    }
}
