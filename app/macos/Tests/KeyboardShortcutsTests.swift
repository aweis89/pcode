import AppKit
import Foundation
import Testing
@testable import Pcode

struct KeyboardShortcutsTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeKeyboardShortcutsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func labelsUseMenuModifierOrder() {
        #expect(Shortcut("k", [.command, .option]).label == "⌥⌘K")
        #expect(Shortcut("u", [.command, .control, .shift]).label == "⌃⇧⌘U")
        #expect(Shortcut("[", .command).label == "⌘[")
        #expect(Shortcut(Shortcut.returnKey, .command).label == "⌘↩")
    }

    @Test func defaultsAreUniqueAndUseCommandOrControl() {
        let all = ShortcutAction.allCases.map(\.defaultShortcut)
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { $0.command || $0.control })
    }

    @Test func overridesRoundTripThroughDefaults() {
        let defaults = freshDefaults()
        let store = ShortcutStore(defaults: defaults)
        #expect(store.shortcut(for: .modelPicker) == Shortcut("l", .command))

        store.set(Shortcut("m", [.command, .shift]), for: .modelPicker)
        store.set(nil, for: .toggleShell)

        let reloaded = ShortcutStore(defaults: defaults)
        #expect(reloaded.shortcut(for: .modelPicker) == Shortcut("m", [.command, .shift]))
        #expect(reloaded.shortcut(for: .toggleShell) == nil)
        #expect(reloaded.label(.toggleShell) == "")
        #expect(reloaded.help("Toggle shell", .toggleShell) == "Toggle shell")
        #expect(reloaded.help("Model", .modelPicker) == "Model (⇧⌘M)")
    }

    @Test func choosingTheDefaultClearsTheOverride() {
        let store = ShortcutStore(defaults: freshDefaults())
        store.set(Shortcut("m", .command), for: .modelPicker)
        #expect(store.isCustomized(.modelPicker))
        store.set(ShortcutAction.modelPicker.defaultShortcut, for: .modelPicker)
        #expect(!store.isCustomized(.modelPicker))
        store.set(nil, for: .usage)
        store.resetAll()
        #expect(store.overrides.isEmpty)
    }

    @Test func unknownSavedIdsAreIgnored() throws {
        let defaults = freshDefaults()
        let raw: [String: Any] = [
            "retiredAction": ["key": "x", "command": true],
            "usage": NSNull(),
            // Hand-edited values that would trap or fire on plain typing.
            "modelPicker": ["key": "ab", "command": true],
            "toggleShell": ["key": "j", "option": true],
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: ShortcutStore.defaultsKey)
        let store = ShortcutStore(defaults: defaults)
        #expect(store.overrides.count == 1)
        #expect(store.shortcut(for: .modelPicker) == ShortcutAction.modelPicker.defaultShortcut)
        #expect(store.shortcut(for: .usage) == nil)
    }

    @Test func conflictsNameTheOtherAction() {
        let store = ShortcutStore(defaults: freshDefaults())
        #expect(store.conflicts(for: .modelPicker).isEmpty)
        store.set(Shortcut("j", .command), for: .modelPicker)
        #expect(store.conflicts(for: .modelPicker) == [.toggleShell])
        #expect(store.conflicts(for: .toggleShell) == [.modelPicker])
    }

    @Test func boundMenuItemsFollowChanges() {
        let store = ShortcutStore(defaults: freshDefaults())
        let item = NSMenuItem(title: "Conductor", action: nil, keyEquivalent: "")
        store.bind(item, to: .toggleConductor)
        #expect(item.keyEquivalent == "k")
        #expect(item.keyEquivalentModifierMask == [.command, .option])

        store.set(Shortcut("y", [.command, .control]), for: .toggleConductor)
        #expect(item.keyEquivalent == "y")
        #expect(item.keyEquivalentModifierMask == [.command, .control])

        store.set(nil, for: .toggleConductor)
        #expect(item.keyEquivalent == "")
    }

    @MainActor @Test func foreignMenuItemsAreReportedButOwnOnesAreNot() {
        let store = ShortcutStore(defaults: freshDefaults())
        let menu = NSMenu()
        let foreign = NSMenuItem(title: "New Window", action: nil, keyEquivalent: "n")
        let mine = NSMenuItem(title: "Conductor", action: nil, keyEquivalent: "")
        menu.addItem(foreign)
        menu.addItem(mine)
        store.bind(mine, to: .toggleConductor)
        #expect(store.foreignMenuItemTitle(for: Shortcut("n", .command), in: menu) == "New Window")
        #expect(store.foreignMenuItemTitle(for: Shortcut("k", [.command, .option]), in: menu) == nil)
        // An uppercase key equivalent means Shift.
        menu.addItem(NSMenuItem(title: "Shifted", action: nil, keyEquivalent: "D"))
        #expect(store.foreignMenuItemTitle(for: Shortcut("d", [.command, .shift]), in: menu) == "Shifted")
    }

    @Test func composerAndNavigationFollowRebinding() {
        let store = ShortcutStore(defaults: freshDefaults())
        let action = { (chars: String, mods: NSEvent.ModifierFlags) in
            ComposerTextView.action(
                keyCode: 0, characters: chars, modifiers: mods,
                onFirstLine: false, onLastLine: false, shortcuts: store)
        }
        #expect(action("A", [.command, .shift]) == .openFilePicker)
        store.set(Shortcut("e", [.command, .control]), for: .insertFile)
        #expect(action("A", [.command, .shift]) == nil)
        #expect(action("e", [.command, .control]) == .openFilePicker)

        // Shift chords are saved unshifted; the event's `characters` are shifted (`{`).
        store.set(Shortcut("[", [.command, .shift]), for: .togglePlan)
        #expect(ComposerTextView.action(
            keyCode: 33, characters: "{", modifiers: [.command, .shift],
            onFirstLine: false, onLastLine: false, shortcutKey: "[", shortcuts: store) == .showPlan)

        typealias Direction = NavigationDirection
        #expect(Direction.shortcut("[", modifiers: .command, shortcuts: store) == .back)
        store.set(Shortcut("h", [.command, .control]), for: .navigateBack)
        #expect(Direction.shortcut("[", modifiers: .command, shortcuts: store) == nil)
        #expect(Direction.shortcut("h", modifiers: [.command, .control], shortcuts: store) == .back)
    }

    /// ⌃⌘[ and ⌃⌘] move between panes; a second binding for agents was invisible to this check.
    @Test func agentsAndPanesDoNotShareKeys() {
        let store = ShortcutStore(defaults: freshDefaults())
        for action in [ShortcutAction.previousAgent, .nextAgent, .focusLeftSpace, .focusRightSpace] {
            #expect(store.conflicts(for: action).isEmpty, "\(action)")
        }
        #expect(PanelSwitcher.shortcut(.gui) == .inspectorApps)
    }

    @Test func filePickerCloseChordFollowsInsertFileRebindingAndUnbinding() throws {
        let store = ShortcutStore(defaults: freshDefaults())
        let picker = TerminalPicker()

        let defaultChord = try #require(ComposerSession.filePickerCloseChord(shortcuts: store))
        #expect(defaultChord.key == "a" && defaultChord.modifiers == [.command, .shift])
        picker.closeChord = defaultChord
        #expect(picker.matchesCloseChord(characters: "A", modifiers: [.command, .shift]))
        #expect(!picker.matchesCloseChord(characters: "e", modifiers: [.command, .control]))

        // Rebinding Insert File updates the close chord so the old shortcut no longer closes it.
        store.set(Shortcut("e", [.command, .control]), for: .insertFile)
        let rebound = try #require(ComposerSession.filePickerCloseChord(shortcuts: store))
        #expect(rebound.key == "e" && rebound.modifiers == [.command, .control])
        picker.closeChord = rebound
        #expect(!picker.matchesCloseChord(characters: "A", modifiers: [.command, .shift]))
        #expect(picker.matchesCloseChord(characters: "e", modifiers: [.command, .control]))

        // Shifted punctuation bindings match via the unshifted shortcutKey.
        store.set(Shortcut("[", [.command, .shift]), for: .insertFile)
        picker.closeChord = try #require(ComposerSession.filePickerCloseChord(shortcuts: store))
        #expect(picker.matchesCloseChord(characters: "{", modifiers: [.command, .shift], shortcutKey: "["))

        // Unbinding Insert File leaves closeChord nil cleanly.
        store.set(nil, for: .insertFile)
        #expect(ComposerSession.filePickerCloseChord(shortcuts: store) == nil)
        picker.closeChord = nil
        #expect(!picker.matchesCloseChord(characters: "a", modifiers: [.command, .shift]))
    }
}
