import AppKit
import Combine
import SwiftUI

/// One key chord: a single unshifted character plus modifiers, as `⌥⌘K`.
struct PCodeShortcut: Codable, Equatable, Hashable {
    /// Lowercased and unshifted (`k`, `1`, `[`), or `\r` for Return.
    var key: String
    var command = false
    var option = false
    var control = false
    var shift = false

    static let returnKey = "\r"

    /// One key with ⌘ or ⌃, as the recorder makes: a hand-edited value that isn't
    /// would trap in `keyEquivalent` or fire on plain typing.
    var isUsable: Bool { key.count == 1 && (command || control) }

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags) {
        self.key = key.lowercased()
        command = modifiers.contains(.command)
        option = modifiers.contains(.option)
        control = modifiers.contains(.control)
        shift = modifiers.contains(.shift)
    }

    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if control { flags.insert(.control) }
        if option { flags.insert(.option) }
        if shift { flags.insert(.shift) }
        if command { flags.insert(.command) }
        return flags
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var flags: SwiftUI.EventModifiers = []
        if control { flags.insert(.control) }
        if option { flags.insert(.option) }
        if shift { flags.insert(.shift) }
        if command { flags.insert(.command) }
        return flags
    }

    var keyEquivalent: KeyEquivalent {
        key == Self.returnKey ? .return : KeyEquivalent(Character(key))
    }

    /// The glyph for the key alone (`K`, `↩`, `[`).
    var keyLabel: String {
        switch key {
        case Self.returnKey: "↩"
        case " ": "Space"
        default: key.uppercased()
        }
    }

    /// Modifiers in Apple's menu order (⌃⌥⇧⌘), then the key: `⌥⌘K`.
    var label: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + keyLabel
    }

    /// Whether a key event with these characters and modifiers is this chord.
    /// `characters` may be shifted (`charactersIgnoringModifiers` keeps Shift);
    /// letters compare case-insensitively.
    func matches(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        let mods = modifiers.intersection([.command, .option, .control, .shift])
        guard mods == modifierFlags, let characters else { return false }
        return characters.lowercased() == key
    }

    func matches(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods == modifierFlags else { return false }
        return Self.key(of: event) == key
    }

    /// The event's key, unshifted and lowercased, or nil for keys a shortcut can't use.
    static func key(of event: NSEvent) -> String? {
        if event.keyCode == 36 || event.keyCode == 76 { return returnKey }
        guard let chars = event.characters(byApplyingModifiers: [])?.lowercased(),
              chars.count == 1, let scalar = chars.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar),
              // Arrows, function keys, and the like live in the private-use area.
              !(0xF700...0xF8FF).contains(scalar.value)
        else { return nil }
        return chars
    }

    /// A chord the recorder accepts: it needs ⌘ or ⌃, so plain typing never fires it.
    static func recorded(from event: NSEvent) -> PCodeShortcut? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.contains(.command) || mods.contains(.control), let key = key(of: event) else { return nil }
        return PCodeShortcut(key, mods)
    }
}

/// Every app-wide shortcut Pcode defines itself. Ghostty's own menu keys (⌘N, ⌘W, ⌘,)
/// and pcode's `key_prefix` chords (⌃Q, ⌃\) are configured elsewhere and not listed.
/// The raw value is the saved id, so keep existing ones stable.
enum PCodeShortcutAction: String, CaseIterable, Identifiable {
    // Sessions
    case openProject
    case findSession
    case forkSession
    case quickAddTask
    case reviewChanges
    case openInEditor
    case quickOpenFile
    case navigateBack
    case navigateForward
    // Composer
    case modelPicker
    case effortUp
    case effortDown
    case togglePlan
    case insertFile
    case dictate
    // Panels
    case commandPalette
    case quickKeys
    case toggleShell
    case toggleSidebarAutoHide
    case toggleInspector
    case expandInspector
    case inspectorFiles
    case inspectorActivity
    case conversationTree
    case inspectorBrowser
    case showSessions
    case showBrowser
    case showBoard
    case showTerminal
    case splitSessions
    case splitBrowser
    case splitBoard
    case splitTerminal
    case toggleSpaceSplit
    case focusLeftSpace
    case focusRightSpace
    case rotateSplits
    case moveSplitLeft
    case moveSplitRight
    case zoomSplit
    case toggleBoard
    case toggleGlobalBrowser
    case findBrowserTab
    case browserHistory
    case toggleConductor
    case usage
    // Unread
    case nextUnread
    case previousUnread
    case toggleUnread

    var id: String { rawValue }

    enum Group: String, CaseIterable, Identifiable {
        case sessions = "Sessions"
        case composer = "Composer"
        case panels = "Panels"
        case unread = "Unread"
        var id: String { rawValue }
    }

    var group: Group {
        switch self {
        case .openProject, .findSession, .forkSession, .quickAddTask, .reviewChanges, .openInEditor, .quickOpenFile,
             .navigateBack, .navigateForward:
            .sessions
        case .modelPicker, .effortUp, .effortDown, .togglePlan, .insertFile, .dictate:
            .composer
        case .commandPalette, .quickKeys, .toggleShell, .toggleSidebarAutoHide, .toggleInspector, .expandInspector, .inspectorFiles,
             .inspectorActivity, .conversationTree, .inspectorBrowser, .toggleBoard, .toggleGlobalBrowser,
             .showSessions, .showBrowser, .showBoard, .showTerminal,
             .splitSessions, .splitBrowser, .splitBoard, .splitTerminal,
             .toggleSpaceSplit, .focusLeftSpace, .focusRightSpace,
             .rotateSplits, .moveSplitLeft, .moveSplitRight, .zoomSplit,
             .findBrowserTab, .browserHistory, .toggleConductor, .usage:
            .panels
        case .nextUnread, .previousUnread, .toggleUnread:
            .unread
        }
    }

    var title: String {
        switch self {
        case .openProject: "Open or add project"
        case .findSession: "Find session"
        case .forkSession: "Fork session"
        case .quickAddTask: "New task"
        case .reviewChanges: "Review session work"
        case .openInEditor: "Open in external editor"
        case .quickOpenFile: "Open file by name"
        case .navigateBack: "Back"
        case .navigateForward: "Forward"
        case .modelPicker: "Switch model"
        case .effortUp: "More thinking effort"
        case .effortDown: "Less thinking effort"
        case .togglePlan: "Show or hide plan"
        case .insertFile: "Insert file"
        case .dictate: "Dictate (hold to talk)"
        case .commandPalette: "Command palette"
        case .quickKeys: "Quick Keys"
        case .toggleShell: "Toggle shell"
        case .toggleSidebarAutoHide: "Auto-hide sidebar"
        case .toggleInspector: "Toggle inspector"
        case .expandInspector: "Expand inspector"
        case .inspectorFiles: "Inspector: Files"
        case .inspectorActivity: "Inspector: Activity"
        case .conversationTree: "Conversation tree"
        case .inspectorBrowser: "Inspector: Browser"
        case .showSessions: "Show Sessions"
        case .showBrowser: "Show Browser"
        case .showBoard: "Show Board"
        case .showTerminal: "Show Terminal"
        case .splitSessions: "Split with Sessions"
        case .splitBrowser: "Split with Browser"
        case .splitBoard: "Split with Board"
        case .splitTerminal: "Split with Terminal"
        case .toggleSpaceSplit: "Toggle workspace split"
        case .focusLeftSpace: "Focus left pane"
        case .focusRightSpace: "Focus right pane"
        case .rotateSplits: "Rotate session split"
        case .moveSplitLeft: "Move session left"
        case .moveSplitRight: "Move session right"
        case .zoomSplit: "Zoom focused session"
        case .toggleBoard: "Task board"
        case .toggleGlobalBrowser: "Browser"
        case .findBrowserTab: "Find browser tab"
        case .browserHistory: "Browser history"
        case .toggleConductor: "Conductor"
        case .usage: "Plan usage"
        case .nextUnread: "Next unread session"
        case .previousUnread: "Previous unread session"
        case .toggleUnread: "Mark as read or unread"
        }
    }

    var defaultShortcut: PCodeShortcut {
        switch self {
        case .openProject: PCodeShortcut("n", [.command, .shift])
        case .findSession: PCodeShortcut("o", [.command, .shift])
        case .forkSession: PCodeShortcut("b", [.command, .shift])
        case .quickAddTask: PCodeShortcut("t", [.command, .shift])
        case .reviewChanges: PCodeShortcut("r", [.command, .control])
        case .openInEditor: PCodeShortcut("o", .command)
        case .quickOpenFile: PCodeShortcut("p", .command)
        case .navigateBack: PCodeShortcut("[", .command)
        case .navigateForward: PCodeShortcut("]", .command)
        case .modelPicker: PCodeShortcut("l", .command)
        case .effortUp: PCodeShortcut("n", [.command, .option])
        case .effortDown: PCodeShortcut("p", [.command, .option])
        case .togglePlan: PCodeShortcut("k", [.command, .shift])
        case .insertFile: PCodeShortcut("a", [.command, .shift])
        case .dictate: PCodeShortcut("v", [.command, .option])
        case .commandPalette: PCodeShortcut("k", .command)
        case .quickKeys: PCodeShortcut(";", .command)
        case .toggleShell: PCodeShortcut("j", .command)
        case .toggleSidebarAutoHide: PCodeShortcut("s", [.command, .option])
        case .toggleInspector: PCodeShortcut("i", .command)
        case .expandInspector: PCodeShortcut("f", [.command, .shift])
        case .inspectorFiles: PCodeShortcut("1", [.command, .option])
        case .inspectorActivity: PCodeShortcut("2", [.command, .option])
        case .conversationTree: PCodeShortcut("t", [.command, .option])
        case .inspectorBrowser: PCodeShortcut("3", [.command, .option])
        case .showSessions: PCodeShortcut("1", [.command, .control])
        case .showBrowser: PCodeShortcut("2", [.command, .control])
        case .showBoard: PCodeShortcut("3", [.command, .control])
        case .showTerminal: PCodeShortcut("4", [.command, .control])
        case .splitSessions: PCodeShortcut("1", [.command, .control, .option])
        case .splitBrowser: PCodeShortcut("2", [.command, .control, .option])
        case .splitBoard: PCodeShortcut("3", [.command, .control, .option])
        case .splitTerminal: PCodeShortcut("4", [.command, .control, .option])
        case .toggleSpaceSplit: PCodeShortcut("\\", [.command, .control])
        case .focusLeftSpace: PCodeShortcut("[", [.command, .control])
        case .focusRightSpace: PCodeShortcut("]", [.command, .control])
        case .rotateSplits: PCodeShortcut("r", [.command, .control, .option])
        case .moveSplitLeft: PCodeShortcut("[", [.command, .control, .option])
        case .moveSplitRight: PCodeShortcut("]", [.command, .control, .option])
        case .zoomSplit: PCodeShortcut("\\", [.command, .control, .option])
        case .toggleBoard: PCodeShortcut("b", [.command, .option])
        case .toggleGlobalBrowser: PCodeShortcut("g", [.command, .option])
        case .findBrowserTab: PCodeShortcut("g", [.command, .control])
        case .browserHistory: PCodeShortcut("y", .command)
        case .toggleConductor: PCodeShortcut("k", [.command, .option])
        case .usage: PCodeShortcut("u", [.command, .shift])
        case .nextUnread: PCodeShortcut("u", [.command, .control])
        case .previousUnread: PCodeShortcut("u", [.command, .control, .shift])
        case .toggleUnread: PCodeShortcut("u", [.command, .option])
        }
    }
}

/// The user's shortcut overrides, saved in `UserDefaults["PCodeKeyboardShortcuts"]` as
/// `{action id: chord}`, where a missing id means the default and `null` means unbound.
/// Menu items registered with `bind(_:to:)` follow changes; SwiftUI views observe it.
final class PCodeShortcutStore: ObservableObject, @unchecked Sendable {
    static let shared = PCodeShortcutStore()
    static let defaultsKey = "PCodeKeyboardShortcuts"

    private let defaults: UserDefaults
    /// Overrides only: `.some(nil)` is "unbound".
    @Published private(set) var overrides: [PCodeShortcutAction: PCodeShortcut?] = [:]
    private var menuItems: [(item: WeakMenuItem, action: PCodeShortcutAction)] = []

    private struct WeakMenuItem { weak var item: NSMenuItem? }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        overrides = Self.load(from: defaults)
    }

    /// The chord for `action`, or nil when the user unbound it.
    func shortcut(for action: PCodeShortcutAction) -> PCodeShortcut? {
        if let override = overrides[action] { return override }
        return action.defaultShortcut
    }

    func isCustomized(_ action: PCodeShortcutAction) -> Bool { overrides[action] != nil }

    /// `⌥⌘K`, or "" when unbound: for hints that drop the chord entirely.
    func label(_ action: PCodeShortcutAction) -> String { shortcut(for: action)?.label ?? "" }

    /// `"Conductor (⌥⌘K)"`, or just `"Conductor"` when unbound.
    func help(_ text: String, _ action: PCodeShortcutAction) -> String {
        guard let shortcut = shortcut(for: action) else { return text }
        return "\(text) (\(shortcut.label))"
    }

    func matches(_ action: PCodeShortcutAction, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        shortcut(for: action)?.matches(characters: characters, modifiers: modifiers) ?? false
    }

    func matches(_ action: PCodeShortcutAction, _ event: NSEvent) -> Bool {
        shortcut(for: action)?.matches(event) ?? false
    }

    /// Other actions bound to the same chord as `action`.
    func conflicts(for action: PCodeShortcutAction) -> [PCodeShortcutAction] {
        guard let mine = shortcut(for: action) else { return [] }
        return PCodeShortcutAction.allCases.filter { $0 != action && shortcut(for: $0) == mine }
    }

    /// Bind `action` to `shortcut` (nil unbinds it). Choosing the default clears the override.
    func set(_ shortcut: PCodeShortcut?, for action: PCodeShortcutAction) {
        if shortcut == action.defaultShortcut {
            overrides.removeValue(forKey: action)
        } else {
            overrides[action] = .some(shortcut)
        }
        save()
    }

    func reset(_ action: PCodeShortcutAction) {
        overrides.removeValue(forKey: action)
        save()
    }

    func resetAll() {
        overrides = [:]
        save()
    }

    /// Give `item` the action's chord now and whenever it changes.
    func bind(_ item: NSMenuItem, to action: PCodeShortcutAction) {
        menuItems.removeAll { $0.item.item == nil || $0.item.item === item }
        menuItems.append((WeakMenuItem(item: item), action))
        apply(action, to: item)
    }

    /// The title of a menu item outside this registry (a Ghostty or system item) that
    /// already answers `shortcut`, which would win over or shadow the Pcode action.
    @MainActor
    func foreignMenuItemTitle(for shortcut: PCodeShortcut, in menu: NSMenu? = nil) -> String? {
        guard let menu = menu ?? NSApp.mainMenu else { return nil }
        for item in menu.items {
            if let submenu = item.submenu, let title = foreignMenuItemTitle(for: shortcut, in: submenu) {
                return title
            }
            guard !item.keyEquivalent.isEmpty, !menuItems.contains(where: { $0.item.item === item }) else { continue }
            // An uppercase key equivalent implies Shift.
            var mods = item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
            if item.keyEquivalent != item.keyEquivalent.lowercased() { mods.insert(.shift) }
            if item.keyEquivalent.lowercased() == shortcut.key, mods == shortcut.modifierFlags {
                return item.title
            }
        }
        return nil
    }

    private func apply(_ action: PCodeShortcutAction, to item: NSMenuItem) {
        if let shortcut = shortcut(for: action) {
            item.keyEquivalent = shortcut.key
            item.keyEquivalentModifierMask = shortcut.modifierFlags
        } else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }

    private func save() {
        var raw: [String: Any] = [:]
        let encoder = JSONEncoder()
        for (action, shortcut) in overrides {
            if let shortcut, let data = try? encoder.encode(shortcut),
               let object = try? JSONSerialization.jsonObject(with: data) {
                raw[action.rawValue] = object
            } else {
                raw[action.rawValue] = NSNull()
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        menuItems.removeAll { $0.item.item == nil }
        for entry in menuItems { if let item = entry.item.item { apply(entry.action, to: item) } }
    }

    static func load(from defaults: UserDefaults) -> [PCodeShortcutAction: PCodeShortcut?] {
        guard let data = defaults.data(forKey: defaultsKey),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        let decoder = JSONDecoder()
        var result: [PCodeShortcutAction: PCodeShortcut?] = [:]
        for (id, value) in raw {
            // Unknown ids come from a newer or older build: ignore them.
            guard let action = PCodeShortcutAction(rawValue: id) else { continue }
            if value is NSNull {
                result[action] = .some(nil)
            } else if let data = try? JSONSerialization.data(withJSONObject: value),
                      let shortcut = try? decoder.decode(PCodeShortcut.self, from: data),
                      shortcut.isUsable {
                result[action] = .some(shortcut)
            }
        }
        return result
    }
}

/// Hint text that follows the user's bindings. These read the store when a view renders;
/// the main containers observe the store so their hints redraw on a rebind.
extension PCodeShortcutAction {
    /// `⌥⌘K`, or "" when unbound.
    var label: String { PCodeShortcutStore.shared.label(self) }
    /// `⌥⌘K`, or nil when unbound: for keycap slots that hide when empty.
    var hint: String? { label.isEmpty ? nil : label }
    /// `"Conductor (⌥⌘K)"`, or `"Conductor"` when unbound.
    func help(_ text: String) -> String { PCodeShortcutStore.shared.help(text, self) }
    /// `"⌘L model"`-style footer chip, or nil when unbound.
    func chip(_ text: String) -> String? { hint.map { "\($0) \(text)" } }

    /// `⌥⌘P / ⌥⌘N` for stepping effort down and up, or nil when neither is bound.
    static var effortHint: String? {
        let keys = [effortDown.label, effortUp.label].filter { !$0.isEmpty }
        return keys.isEmpty ? nil : keys.joined(separator: " / ")
    }

    /// `⌘L / /model`, or `/model` when the shortcut is unbound.
    static var modelHint: String { modelPicker.hint.map { "\($0) / /model" } ?? "/model" }
}

extension View {
    /// Bind this (usually hidden) button to `action`'s current chord, or to nothing when unbound.
    /// Pass the observed store so the view rebuilds when the chord changes.
    @ViewBuilder
    func pcodeShortcut(_ action: PCodeShortcutAction, store: PCodeShortcutStore = .shared) -> some View {
        if let shortcut = store.shortcut(for: action) {
            keyboardShortcut(shortcut.keyEquivalent, modifiers: shortcut.eventModifiers)
        } else {
            self
        }
    }
}
