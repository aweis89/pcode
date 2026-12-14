import AppKit
import Foundation
import Testing
@testable import Ghostty

struct PCodeKeyboardShortcutsTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeKeyboardShortcutsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func labelsUseMenuModifierOrder() {
        #expect(PCodeShortcut("k", [.command, .option]).label == "⌥⌘K")
        #expect(PCodeShortcut("u", [.command, .control, .shift]).label == "⌃⇧⌘U")
        #expect(PCodeShortcut("[", .command).label == "⌘[")
        #expect(PCodeShortcut(PCodeShortcut.returnKey, .command).label == "⌘↩")
    }

    @Test func defaultsAreUniqueAndUseCommandOrControl() {
        let all = PCodeShortcutAction.allCases.map(\.defaultShortcut)
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { $0.command || $0.control })
    }

    @Test func overridesRoundTripThroughDefaults() {
        let defaults = freshDefaults()
        let store = PCodeShortcutStore(defaults: defaults)
        #expect(store.shortcut(for: .modelPicker) == PCodeShortcut("l", .command))

        store.set(PCodeShortcut("m", [.command, .shift]), for: .modelPicker)
        store.set(nil, for: .toggleShell)

        let reloaded = PCodeShortcutStore(defaults: defaults)
        #expect(reloaded.shortcut(for: .modelPicker) == PCodeShortcut("m", [.command, .shift]))
        #expect(reloaded.shortcut(for: .toggleShell) == nil)
        #expect(reloaded.label(.toggleShell) == "")
        #expect(reloaded.help("Toggle shell", .toggleShell) == "Toggle shell")
        #expect(reloaded.help("Model", .modelPicker) == "Model (⇧⌘M)")
    }

    @Test func choosingTheDefaultClearsTheOverride() {
        let store = PCodeShortcutStore(defaults: freshDefaults())
        store.set(PCodeShortcut("m", .command), for: .modelPicker)
        #expect(store.isCustomized(.modelPicker))
        store.set(PCodeShortcutAction.modelPicker.defaultShortcut, for: .modelPicker)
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
        defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: PCodeShortcutStore.defaultsKey)
        let store = PCodeShortcutStore(defaults: defaults)
        #expect(store.overrides.count == 1)
        #expect(store.shortcut(for: .modelPicker) == PCodeShortcutAction.modelPicker.defaultShortcut)
        #expect(store.shortcut(for: .usage) == nil)
    }

    @Test func conflictsNameTheOtherAction() {
        let store = PCodeShortcutStore(defaults: freshDefaults())
        #expect(store.conflicts(for: .modelPicker).isEmpty)
        store.set(PCodeShortcut("j", .command), for: .modelPicker)
        #expect(store.conflicts(for: .modelPicker) == [.toggleShell])
        #expect(store.conflicts(for: .toggleShell) == [.modelPicker])
    }

    @Test func boundMenuItemsFollowChanges() {
        let store = PCodeShortcutStore(defaults: freshDefaults())
        let item = NSMenuItem(title: "Conductor", action: nil, keyEquivalent: "")
        store.bind(item, to: .toggleConductor)
        #expect(item.keyEquivalent == "k")
        #expect(item.keyEquivalentModifierMask == [.command, .option])

        store.set(PCodeShortcut("y", [.command, .control]), for: .toggleConductor)
        #expect(item.keyEquivalent == "y")
        #expect(item.keyEquivalentModifierMask == [.command, .control])

        store.set(nil, for: .toggleConductor)
        #expect(item.keyEquivalent == "")
    }

    @MainActor @Test func foreignMenuItemsAreReportedButOwnOnesAreNot() {
        let store = PCodeShortcutStore(defaults: freshDefaults())
        let menu = NSMenu()
        let foreign = NSMenuItem(title: "New Window", action: nil, keyEquivalent: "n")
        let mine = NSMenuItem(title: "Conductor", action: nil, keyEquivalent: "")
        menu.addItem(foreign)
        menu.addItem(mine)
        store.bind(mine, to: .toggleConductor)
        #expect(store.foreignMenuItemTitle(for: PCodeShortcut("n", .command), in: menu) == "New Window")
        #expect(store.foreignMenuItemTitle(for: PCodeShortcut("k", [.command, .option]), in: menu) == nil)
        // An uppercase key equivalent means Shift.
        menu.addItem(NSMenuItem(title: "Shifted", action: nil, keyEquivalent: "D"))
        #expect(store.foreignMenuItemTitle(for: PCodeShortcut("d", [.command, .shift]), in: menu) == "Shifted")
    }

    @Test func composerAndNavigationFollowRebinding() {
        let store = PCodeShortcutStore(defaults: freshDefaults())
        let action = { (chars: String, mods: NSEvent.ModifierFlags) in
            PCodeComposerTextView.action(
                keyCode: 0, characters: chars, modifiers: mods,
                onFirstLine: false, onLastLine: false, shortcuts: store)
        }
        #expect(action("A", [.command, .shift]) == .openFilePicker)
        store.set(PCodeShortcut("e", [.command, .control]), for: .insertFile)
        #expect(action("A", [.command, .shift]) == nil)
        #expect(action("e", [.command, .control]) == .openFilePicker)

        // Shift chords are saved unshifted; the event's `characters` are shifted (`{`).
        store.set(PCodeShortcut("[", [.command, .shift]), for: .togglePlan)
        #expect(PCodeComposerTextView.action(
            keyCode: 33, characters: "{", modifiers: [.command, .shift],
            onFirstLine: false, onLastLine: false, shortcutKey: "[", shortcuts: store) == .showPlan)

        typealias Direction = PCodeNavigationDirection
        #expect(Direction.shortcut("[", modifiers: .command, shortcuts: store) == .back)
        store.set(PCodeShortcut("h", [.command, .control]), for: .navigateBack)
        #expect(Direction.shortcut("[", modifiers: .command, shortcuts: store) == nil)
        #expect(Direction.shortcut("h", modifiers: [.command, .control], shortcuts: store) == .back)
    }
}
