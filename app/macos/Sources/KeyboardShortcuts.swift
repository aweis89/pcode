import AppKit
import Combine
import SwiftUI

/// One key chord: a single unshifted character plus modifiers, as `⌥⌘K`.
struct Shortcut: Codable, Equatable, Hashable {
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

    /// The SwiftUI key equivalent for this chord.
    ///
    /// macOS SwiftUI's `NSHostingView.performKeyEquivalent` relies on an uppercase character
    /// to enforce Shift for letters (a lowercase letter paired with `.shift` can match
    /// unshifted `⌘<key>`). Uppercasing when `shift` is set keeps `⇧⌘<key>` distinct from
    /// unshifted `⌘<key>` while leaving Return and non-letter keys unchanged.
    var keyEquivalent: KeyEquivalent {
        if key == Self.returnKey { return .return }
        let upper = shift ? key.uppercased() : key
        return KeyEquivalent(Character(upper.count == 1 ? upper : key))
    }

    var keyboardShortcut: SwiftUI.KeyboardShortcut {
        SwiftUI.KeyboardShortcut(keyEquivalent, modifiers: eventModifiers)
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

    /// Whether `modifiers` matches this chord's Command/Option/Control/Shift flags exactly.
    func matchesModifiers(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .option, .control, .shift]) == modifierFlags
    }

    /// Whether a SwiftUI `.keyboardShortcut` button firing for `event` has matching modifier
    /// flags. Guards shifted non-letter keys (such as `⇧⌘[`) and Caps Lock when AppKit
    /// dispatches through `NSApp.sendEvent`; nil or non-keyDown events return `true` so
    /// direct programmatic calls aren't blocked.
    func allowsActionDispatch(for event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return true }
        return matchesModifiers(event.modifierFlags)
    }

    /// Whether a key event with these characters and modifiers is this chord.
    /// `characters` may be shifted (`charactersIgnoringModifiers` keeps Shift);
    /// letters compare case-insensitively.
    func matches(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard matchesModifiers(modifiers), let characters else { return false }
        return characters.lowercased() == key
    }

    func matches(_ event: NSEvent) -> Bool {
        guard matchesModifiers(event.modifierFlags) else { return false }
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
    static func recorded(from event: NSEvent) -> Shortcut? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.contains(.command) || mods.contains(.control), let key = key(of: event) else { return nil }
        return Shortcut(key, mods)
    }
}

/// Every app-wide shortcut Pcode defines itself. Ghostty's own menu keys (⌘N, ⌘W, ⌘,)
/// and pcode's `key_prefix` chords (⌃Q, ⌃\) are configured elsewhere and not listed.
/// The raw value is the saved id, so keep existing ones stable.
enum ShortcutAction: String, CaseIterable, Identifiable {
    // Sessions
    case openProject
    case findSession
    case forkSession
    case showForks
    case sessionInfo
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
    case toggleThinking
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
    case inspectorApps
    case toggleLiveBrowser
    case conversationTree
    case previousAgent
    case nextAgent
    case showSessions
    case showBoard
    case showTerminal
    case splitSessions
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
        case .openProject, .findSession, .forkSession, .showForks, .sessionInfo, .quickAddTask, .reviewChanges, .openInEditor, .quickOpenFile,
             .navigateBack, .navigateForward:
            .sessions
        case .modelPicker, .effortUp, .effortDown, .toggleThinking, .togglePlan, .insertFile, .dictate:
            .composer
        case .commandPalette, .quickKeys, .toggleShell, .toggleSidebarAutoHide, .toggleInspector, .expandInspector, .inspectorFiles,
             .inspectorActivity, .inspectorApps, .toggleLiveBrowser, .conversationTree, .previousAgent, .nextAgent, .toggleBoard,
             .showSessions, .showBoard, .showTerminal,
             .splitSessions, .splitBoard, .splitTerminal,
             .toggleSpaceSplit, .focusLeftSpace, .focusRightSpace,
             .rotateSplits, .moveSplitLeft, .moveSplitRight, .zoomSplit,
             .toggleConductor, .usage:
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
        case .showForks: "Show forks"
        case .sessionInfo: "Session info"
        case .quickAddTask: "New task"
        case .reviewChanges: "Review session work"
        case .openInEditor: "Open in external editor"
        case .quickOpenFile: "Open file by name"
        case .navigateBack: "Back"
        case .navigateForward: "Forward"
        case .modelPicker: "Switch model"
        case .effortUp: "More thinking effort"
        case .effortDown: "Less thinking effort"
        case .toggleThinking: "Show or hide thinking"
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
        case .inspectorApps: "Inspector: Apps"
        case .toggleLiveBrowser: "Browser"
        case .conversationTree: "Conversation tree"
        case .previousAgent: "Previous agent"
        case .nextAgent: "Next agent"
        case .showSessions: "Show Sessions"
        case .showBoard: "Show Board"
        case .showTerminal: "Show Terminal"
        case .splitSessions: "Split with Sessions"
        case .splitBoard: "Split with Board"
        case .splitTerminal: "Split with Terminal"
        case .toggleSpaceSplit: "Toggle workspace split"
        case .focusLeftSpace: "Focus left pane"
        case .focusRightSpace: "Focus right pane"
        case .rotateSplits: "Rotate session split"
        case .moveSplitLeft: "Move session left"
        case .moveSplitRight: "Move session right"
        case .zoomSplit: "Maximize or restore pane"
        case .toggleBoard: "Task board"
        case .toggleConductor: "Conductor"
        case .usage: "Plan usage"
        case .nextUnread: "Next unread session"
        case .previousUnread: "Previous unread session"
        case .toggleUnread: "Mark as read or unread"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .openProject: Shortcut("n", [.command, .shift])
        case .findSession: Shortcut("o", [.command, .shift])
        case .forkSession: Shortcut("b", [.command, .shift])
        case .showForks: Shortcut("b", [.command, .control])
        case .sessionInfo: Shortcut("i", [.command, .control])
        case .quickAddTask: Shortcut("t", [.command, .shift])
        case .reviewChanges: Shortcut("r", [.command, .control])
        case .openInEditor: Shortcut("o", .command)
        case .quickOpenFile: Shortcut("p", .command)
        case .navigateBack: Shortcut("[", .command)
        case .navigateForward: Shortcut("]", .command)
        case .modelPicker: Shortcut("l", .command)
        case .effortUp: Shortcut("n", [.command, .option])
        case .effortDown: Shortcut("p", [.command, .option])
        case .toggleThinking: Shortcut("t", [.command, .control])
        case .togglePlan: Shortcut("k", [.command, .shift])
        case .insertFile: Shortcut("a", [.command, .shift])
        case .dictate: Shortcut("v", [.command, .option])
        case .commandPalette: Shortcut("k", .command)
        case .quickKeys: Shortcut(";", .command)
        case .toggleShell: Shortcut("j", .command)
        case .toggleSidebarAutoHide: Shortcut("s", [.command, .option])
        case .toggleInspector: Shortcut("i", .command)
        case .expandInspector: Shortcut("f", [.command, .shift])
        case .inspectorFiles: Shortcut("1", [.command, .option])
        case .inspectorActivity: Shortcut("2", [.command, .option])
        case .inspectorApps: Shortcut("3", [.command, .option])
        case .toggleLiveBrowser: Shortcut("l", [.command, .option])
        case .conversationTree: Shortcut("t", [.command, .option])
        case .previousAgent: Shortcut("[", [.command, .option])
        case .nextAgent: Shortcut("]", [.command, .option])
        case .showSessions: Shortcut("1", [.command, .control])
        case .showBoard: Shortcut("3", [.command, .control])
        case .showTerminal: Shortcut("4", [.command, .control])
        case .splitSessions: Shortcut("1", [.command, .control, .option])
        case .splitBoard: Shortcut("3", [.command, .control, .option])
        case .splitTerminal: Shortcut("4", [.command, .control, .option])
        case .toggleSpaceSplit: Shortcut("\\", [.command, .control])
        case .focusLeftSpace: Shortcut("[", [.command, .control])
        case .focusRightSpace: Shortcut("]", [.command, .control])
        case .rotateSplits: Shortcut("r", [.command, .control, .option])
        case .moveSplitLeft: Shortcut("[", [.command, .control, .option])
        case .moveSplitRight: Shortcut("]", [.command, .control, .option])
        case .zoomSplit: Shortcut("\\", [.command, .control, .option])
        case .toggleBoard: Shortcut("b", [.command, .option])
        case .toggleConductor: Shortcut("k", [.command, .option])
        case .usage: Shortcut("u", [.command, .shift])
        case .nextUnread: Shortcut("u", [.command, .control])
        case .previousUnread: Shortcut("u", [.command, .control, .shift])
        case .toggleUnread: Shortcut("u", [.command, .option])
        }
    }
}

extension ShortcutAction {
    /// The extension whose page this is about, if any.
    var pageExtension: AppExtension? {
        switch self {
        case .showBoard, .splitBoard, .toggleBoard, .quickAddTask: .board
        case .showTerminal, .splitTerminal: .terminal
        default: nil
        }
    }

    /// Whether Settings and the conflict check know it: not while its extension is off.
    @MainActor var isOffered: Bool { pageExtension.map(ExtensionStore.shared.isAdded) ?? true }
}

/// The user's shortcut overrides, saved in `UserDefaults["PCodeKeyboardShortcuts"]` as
/// `{action id: chord}`, where a missing id means the default and `null` means unbound.
/// Menu items registered with `bind(_:to:)` follow changes; SwiftUI views observe it.
final class ShortcutStore: ObservableObject, @unchecked Sendable {
    static let shared = ShortcutStore()
    static let defaultsKey = "PCodeKeyboardShortcuts"

    private let defaults: UserDefaults
    /// Overrides only: `.some(nil)` is "unbound".
    @Published private(set) var overrides: [ShortcutAction: Shortcut?] = [:]
    private var menuItems: [(item: WeakMenuItem, action: ShortcutAction)] = []

    private struct WeakMenuItem { weak var item: NSMenuItem? }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        overrides = Self.load(from: defaults)
    }

    /// The chord for `action`, or nil when the user unbound it.
    func shortcut(for action: ShortcutAction) -> Shortcut? {
        if let override = overrides[action] { return override }
        return action.defaultShortcut
    }

    func isCustomized(_ action: ShortcutAction) -> Bool { overrides[action] != nil }

    /// Whether any app shortcut differs from its built-in default.
    var hasCustomizations: Bool { !overrides.isEmpty }

    /// `⌥⌘K`, or "" when unbound: for hints that drop the chord entirely.
    func label(_ action: ShortcutAction) -> String { shortcut(for: action)?.label ?? "" }

    /// `"Conductor (⌥⌘K)"`, or just `"Conductor"` when unbound.
    func help(_ text: String, _ action: ShortcutAction) -> String {
        guard let shortcut = shortcut(for: action) else { return text }
        return "\(text) (\(shortcut.label))"
    }

    func matches(_ action: ShortcutAction, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        shortcut(for: action)?.matches(characters: characters, modifiers: modifiers) ?? false
    }

    func matches(_ action: ShortcutAction, _ event: NSEvent) -> Bool {
        shortcut(for: action)?.matches(event) ?? false
    }

    /// Other actions bound to the same chord as `action`.
    func conflicts(for action: ShortcutAction) -> [ShortcutAction] {
        guard let mine = shortcut(for: action) else { return [] }
        return ShortcutAction.allCases.filter { $0 != action && shortcut(for: $0) == mine }
    }

    /// Bind `action` to `shortcut` (nil unbinds it). Choosing the default clears the override.
    func set(_ shortcut: Shortcut?, for action: ShortcutAction) {
        if shortcut == action.defaultShortcut {
            overrides.removeValue(forKey: action)
        } else {
            overrides[action] = .some(shortcut)
        }
        save()
    }

    func reset(_ action: ShortcutAction) {
        overrides.removeValue(forKey: action)
        save()
    }

    func resetAll() {
        overrides = [:]
        save()
    }

    /// Give `item` the action's chord now and whenever it changes.
    func bind(_ item: NSMenuItem, to action: ShortcutAction) {
        menuItems.removeAll { $0.item.item == nil || $0.item.item === item }
        menuItems.append((WeakMenuItem(item: item), action))
        apply(action, to: item)
    }

    /// The title of a menu item outside this registry (a Ghostty or system item) that
    /// already answers `shortcut`, which would win over or shadow the Pcode action.
    @MainActor
    func foreignMenuItemTitle(for shortcut: Shortcut, in menu: NSMenu? = nil) -> String? {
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

    private func apply(_ action: ShortcutAction, to item: NSMenuItem) {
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

    static func load(from defaults: UserDefaults) -> [ShortcutAction: Shortcut?] {
        guard let data = defaults.data(forKey: defaultsKey),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        let decoder = JSONDecoder()
        var result: [ShortcutAction: Shortcut?] = [:]
        for (id, value) in raw {
            // Unknown ids come from a newer or older build: ignore them.
            guard let action = ShortcutAction(rawValue: id) else { continue }
            if value is NSNull {
                result[action] = .some(nil)
            } else if let data = try? JSONSerialization.data(withJSONObject: value),
                      let shortcut = try? decoder.decode(Shortcut.self, from: data),
                      shortcut.isUsable {
                result[action] = .some(shortcut)
            }
        }
        return result
    }
}

/// Hint text that follows the user's bindings. These read the store when a view renders;
/// the main containers observe the store so their hints redraw on a rebind.
extension ShortcutAction {
    /// `⌥⌘K`, or "" when unbound.
    var label: String { ShortcutStore.shared.label(self) }
    /// `⌥⌘K`, or nil when unbound: for keycap slots that hide when empty.
    var hint: String? { label.isEmpty ? nil : label }
    /// `"Conductor (⌥⌘K)"`, or `"Conductor"` when unbound.
    func help(_ text: String) -> String { ShortcutStore.shared.help(text, self) }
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
    func pcodeShortcut(_ action: ShortcutAction, store: ShortcutStore = .shared) -> some View {
        if let shortcut = store.shortcut(for: action) {
            keyboardShortcut(shortcut.keyboardShortcut)
        } else {
            self
        }
    }
}
