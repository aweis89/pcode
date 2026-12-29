import AppKit
import Foundation
import SwiftUI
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

    private func makeKeyEvent(
        keyCode: UInt16,
        characters: String,
        ignoringModifiers: String? = nil,
        modifiers: NSEvent.ModifierFlags,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: ignoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode))
    }

    @Test func keyEquivalentUppercasesShiftedLettersOnly() {
        #expect(Shortcut("f", [.command, .shift]).keyEquivalent.character == "F")
        #expect(Shortcut("u", [.command, .shift]).keyEquivalent.character == "U")
        #expect(Shortcut("b", [.command, .shift]).keyEquivalent.character == "B")
        #expect(Shortcut("u", [.command, .control, .shift]).keyEquivalent.character == "U")

        #expect(Shortcut("f", .command).keyEquivalent.character == "f")
        #expect(Shortcut("k", .command).keyEquivalent.character == "k")
        #expect(Shortcut(";", .command).keyEquivalent.character == ";")
        #expect(Shortcut("[", [.command, .shift]).keyEquivalent.character == "[")
        #expect(Shortcut("\\", [.command, .control]).keyEquivalent.character == "\\")
        #expect(Shortcut(Shortcut.returnKey, [.command, .shift]).keyEquivalent.character == KeyEquivalent.return.character)
    }

    @Test func exactModifierMatchingRejectsUnshiftedAndExtraModifiers() throws {
        let expandInspector = ShortcutAction.expandInspector.defaultShortcut // ⇧⌘F
        let usage = ShortcutAction.usage.defaultShortcut // ⇧⌘U
        let forkSession = ShortcutAction.forkSession.defaultShortcut // ⇧⌘B
        let shiftedBracket = Shortcut("[", [.command, .shift])

        let cmdF = try makeKeyEvent(keyCode: 3, characters: "f", modifiers: .command)
        let cmdFCaps = try makeKeyEvent(keyCode: 3, characters: "F", modifiers: [.command, .capsLock])
        let shiftCmdF = try makeKeyEvent(keyCode: 3, characters: "F", modifiers: [.command, .shift])
        let optShiftCmdF = try makeKeyEvent(keyCode: 3, characters: "F", modifiers: [.command, .option, .shift])

        let cmdU = try makeKeyEvent(keyCode: 32, characters: "u", modifiers: .command)
        let shiftCmdU = try makeKeyEvent(keyCode: 32, characters: "U", modifiers: [.command, .shift])

        let cmdB = try makeKeyEvent(keyCode: 11, characters: "b", modifiers: .command)
        let shiftCmdB = try makeKeyEvent(keyCode: 11, characters: "B", modifiers: [.command, .shift])

        let cmdBracket = try makeKeyEvent(keyCode: 33, characters: "[", modifiers: .command)
        let shiftCmdBracket = try makeKeyEvent(keyCode: 33, characters: "{", modifiers: [.command, .shift])

        #expect(!expandInspector.matches(cmdF))
        #expect(!expandInspector.allowsActionDispatch(for: cmdF))
        #expect(!expandInspector.matches(cmdFCaps))
        #expect(!expandInspector.allowsActionDispatch(for: cmdFCaps))
        #expect(!expandInspector.matches(optShiftCmdF))
        #expect(!expandInspector.allowsActionDispatch(for: optShiftCmdF))
        #expect(expandInspector.matches(shiftCmdF))
        #expect(expandInspector.allowsActionDispatch(for: shiftCmdF))

        #expect(!usage.matches(cmdU))
        #expect(!usage.allowsActionDispatch(for: cmdU))
        #expect(usage.matches(shiftCmdU))
        #expect(usage.allowsActionDispatch(for: shiftCmdU))

        #expect(!forkSession.matches(cmdB))
        #expect(!forkSession.allowsActionDispatch(for: cmdB))
        #expect(forkSession.matches(shiftCmdB))
        #expect(forkSession.allowsActionDispatch(for: shiftCmdB))

        // Punctuation keys with Shift reject unshifted ⌘[ and accept ⇧⌘[.
        #expect(!shiftedBracket.matches(cmdBracket))
        #expect(!shiftedBracket.allowsActionDispatch(for: cmdBracket))
        #expect(shiftedBracket.matches(shiftCmdBracket))
        #expect(shiftedBracket.allowsActionDispatch(for: shiftCmdBracket))

        // Non-keyDown and nil events do not block programmatic dispatch.
        let other = try #require(NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0))
        #expect(expandInspector.allowsActionDispatch(for: nil))
        #expect(expandInspector.allowsActionDispatch(for: other))
    }

    @MainActor @Test func workspaceShortcutKeysRejectUnshiftedCommandAndFireShifted() throws {
        let store = ShortcutStore(defaults: freshDefaults())
        var fired: [ShortcutAction] = []
        let host = NSHostingView(rootView: WorkspaceShortcutKeys(
            boardEnabled: true,
            terminalOffered: true,
            shortcuts: store
        ) { fired.append($0) })
        host.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date())
        defer { window.contentView = nil }

        // Unshifted ⌘F, ⌘U, ⌘B must not trigger ⇧⌘F, ⇧⌘U, ⇧⌘B or swallow the events.
        #expect(!window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 3, characters: "f", modifiers: .command, windowNumber: window.windowNumber)))
        #expect(!window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 32, characters: "u", modifiers: .command, windowNumber: window.windowNumber)))
        #expect(!window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 11, characters: "b", modifiers: .command, windowNumber: window.windowNumber)))
        #expect(fired.isEmpty)

        // Shifted ⇧⌘F, ⇧⌘U, ⇧⌘B still fire their workspace shortcuts.
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 3, characters: "F", modifiers: [.command, .shift], windowNumber: window.windowNumber)))
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 32, characters: "U", modifiers: [.command, .shift], windowNumber: window.windowNumber)))
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 11, characters: "B", modifiers: [.command, .shift], windowNumber: window.windowNumber)))
        #expect(fired == [.expandInspector, .usage, .forkSession])

        // Unshifted vs shifted siblings, Caps Lock, and punctuation keys keep working.
        fired.removeAll()
        #expect(!window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 3, characters: "F", modifiers: [.command, .capsLock], windowNumber: window.windowNumber)))
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 3, characters: "F", modifiers: [.command, .shift, .capsLock], windowNumber: window.windowNumber)))
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 40, characters: "k", modifiers: .command, windowNumber: window.windowNumber)))
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 40, characters: "K", modifiers: [.command, .shift], windowNumber: window.windowNumber)))
        #expect(window.performKeyEquivalent(with: try makeKeyEvent(
            keyCode: 42, characters: "\u{1c}", ignoringModifiers: "\\", modifiers: [.command, .control],
            windowNumber: window.windowNumber)))
        #expect(fired == [.expandInspector, .commandPalette, .togglePlan, .toggleSpaceSplit])
    }
}
