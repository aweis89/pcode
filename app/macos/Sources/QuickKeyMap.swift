import AppKit
import Combine

// Quick Keys: tap one modifier (or press ⌘;), let go, then press plain letters. This file is
// the vocabulary: what each sequence does. `QuickKeys` runs it, `QuickKeysPanel`
// draws it, and `Workspace+QuickKeys` carries commands out.

/// Something a key sequence runs. App shortcuts are reused as they are, so an action with a
/// chord and a sequence is still one action; `quick` holds those that never had a chord.
enum QuickCommand: Hashable {
    case app(ShortcutAction)
    case quick(QuickKeyAction)
    /// Switch to the Nth Space, or open it in its own window (one-based).
    case space(Int, newWindow: Bool)
    /// The user's own `/bind` entry for this key.
    case custom(String)
}

enum QuickKeyAction: String, CaseIterable {
    // Workspace
    case jump, newSession, lastSession, nextSession, previousSession, archivedSessions, settings, shortcutSettings
    // Panes and windows
    case zoomPane, onlyPane, closePane, swapPanes, equalPanes, widerPane, narrowerPane, nextWindow, previousSpace
    // Session
    case sideChat, nextQuestion, clickByLetter, previousPrompt, nextPrompt, foldWork, mainAgent, openFork
    // Terminal
    case newTerminalTab, nextTerminalTab, previousTerminalTab, closeTerminalTab, findInTerminal
    // Board
    case boardRun, boardEdit, boardDone, boardFilter, boardInbox, boardSummarize, boardCopyID
    case boardNextProject, boardPreviousProject
}

extension QuickCommand {
    /// Runs again without the trigger while the keys keep coming (`w . . .`). Only commands on
    /// punctuation: people type straight after moving to a session or changing its effort,
    /// and "just" must not lose its j to another step.
    var repeats: Bool {
        switch self {
        case .app(let action): [.previousAgent, .nextAgent].contains(action)
        case .quick(let action):
            [
                .widerPane, .narrowerPane, .nextTerminalTab, .previousTerminalTab,
                .boardNextProject, .boardPreviousProject, .previousPrompt, .nextPrompt,
            ].contains(action)
        case .space, .custom: false
        }
    }

    /// Not while it is about a page whose extension is off.
    @MainActor var isOffered: Bool { if case .app(let action) = self { action.isOffered } else { true } }
}

extension QuickCommand {
    /// Means nothing without a split, a sub-agent, a second window, tab or project: left off
    /// the panel until there is one.
    var needsLayout: Bool {
        switch self {
        case .app(let action):
            return [
                .focusLeftSpace, .focusRightSpace, .moveSplitLeft, .moveSplitRight, .previousAgent, .nextAgent,
            ].contains(action)
        case .quick(let action):
            return [
                .zoomPane, .onlyPane, .closePane, .swapPanes, .equalPanes, .widerPane, .narrowerPane, .nextWindow,
                .previousSpace, .nextTerminalTab, .previousTerminalTab, .boardNextProject,
                .boardPreviousProject, .mainAgent, .openFork,
            ].contains(action)
        case .space, .custom: return false
        }
    }
}

/// Where a sequence works: everywhere, or only while one surface has focus.
enum QuickScope: Hashable {
    case workspace
    case surface(WorkspaceSurface)

    var id: String {
        switch self {
        case .workspace: "workspace"
        case .surface(let surface): surface.rawValue
        }
    }

    var title: String {
        switch self {
        case .workspace: "Everywhere"
        case .surface(let surface): surface.rawValue.capitalized
        }
    }

    /// The order surfaces are listed in, on the panel and in Settings.
    static let surfaces: [WorkspaceSurface] = [.sessions, .terminal, .board]
    static let all: [QuickScope] = [.workspace] + surfaces.map(QuickScope.surface)
}

/// One default sequence. `title` is what the panel says; a command may read differently in
/// different places, so it belongs to the binding.
struct QuickBinding: Hashable, Identifiable {
    let scope: QuickScope
    /// The keys as shipped.
    let defaultKeys: String
    let command: QuickCommand
    let title: String

    /// Names the binding in the user's overrides: its scope and first shipped keys. One whose
    /// default later moved keeps its old name, so a saved change stays with its command.
    let id: String

    init(
        _ scope: QuickScope, _ keys: String, _ command: QuickCommand, _ title: String,
        savedAs name: String? = nil
    ) {
        id = "\(scope.id).\(name ?? keys)"
        self.scope = scope
        defaultKeys = keys
        self.command = command
        self.title = title
    }
}

/// A key that leads to more keys.
struct QuickGroup: Hashable {
    let scope: QuickScope
    let keys: String
    let title: String
}

/// The sequences in force: the defaults with the user's changes on top.
struct QuickKeyMap: Equatable {
    static let groups: [QuickGroup] = [
        .init(scope: .workspace, keys: "w", title: "Panes & windows"),
        .init(scope: .workspace, keys: "g", title: "Go to"),
        .init(scope: .workspace, keys: customPrefix, title: "Your commands"),
        .init(scope: .workspace, keys: "wn", title: "Open Space in new window"),
        .init(scope: .surface(.sessions), keys: "i", title: "Inspector"),
        .init(scope: .surface(.sessions), keys: "e", title: "Thinking"),
    ]
    static let customPrefix = "x"
    static let maximumLength = 3

    /// Keys the panel itself uses, so no binding can take them.
    static let reserved: Set<Character> = ["/", "?"]

    /// Workspace keys mean the same everywhere, so a surface's own must keep clear of them
    /// (`problem` checks it), including the pages' while their extension is off: adding one
    /// must not move a key someone has learned.
    static let defaults: [QuickBinding] = workspace + sessions + terminal + board

    private static let workspace: [QuickBinding] = [
        .init(.workspace, "s", .app(.showSessions), "Sessions"),
        .init(.workspace, "t", .app(.showTerminal), "Terminal"),
        .init(.workspace, "k", .app(.showBoard), "Board"),
        .init(.workspace, "j", .quick(.jump), "Jump to session…"),
        .init(.workspace, "n", .quick(.newSession), "New session"),
        .init(.workspace, "p", .app(.openProject), "New session in project…"),
        .init(.workspace, "c", .app(.toggleConductor), "Conductor"),
        .init(.workspace, "h", .app(.focusLeftSpace), "Focus left"),
        .init(.workspace, "l", .app(.focusRightSpace), "Focus right"),

        .init(.workspace, "ws", .app(.splitSessions), "Sessions"),
        .init(.workspace, "wt", .app(.splitTerminal), "Terminal"),
        .init(.workspace, "wk", .app(.splitBoard), "Board"),
        .init(.workspace, "wh", .app(.focusLeftSpace), "Focus left"),
        .init(.workspace, "wl", .app(.focusRightSpace), "Focus right"),
        .init(.workspace, "wz", .quick(.zoomPane), "Maximize or restore"),
        .init(.workspace, "wo", .quick(.onlyPane), "Keep only this pane"),
        .init(.workspace, "wq", .quick(.closePane), "Close pane"),
        .init(.workspace, "wr", .quick(.swapPanes), "Swap or rotate"),
        .init(.workspace, "w=", .quick(.equalPanes), "Equal widths"),
        .init(.workspace, "w.", .quick(.widerPane), "Wider"),
        .init(.workspace, "w,", .quick(.narrowerPane), "Narrower"),
        .init(.workspace, "wH", .app(.moveSplitLeft), "Move session left"),
        .init(.workspace, "wL", .app(.moveSplitRight), "Move session right"),
        .init(.workspace, "we", .app(.toggleSidebarAutoHide), "Auto-hide sidebar"),
        .init(.workspace, "ww", .quick(.nextWindow), "Next window"),

        .init(.workspace, "gg", .quick(.lastSession), "Last session"),
        .init(.workspace, "gj", .quick(.nextSession), "Next session"),
        .init(.workspace, "gk", .quick(.previousSession), "Previous session"),
        .init(.workspace, "gq", .quick(.nextQuestion), "Next question"),
        .init(.workspace, "gu", .app(.nextUnread), "Next unread"),
        .init(.workspace, "gU", .app(.previousUnread), "Previous unread"),
        .init(.workspace, "gs", .app(.findSession), "Find session…"),
        .init(.workspace, "gr", .app(.reviewChanges), "Review work"),
        .init(.workspace, "gb", .app(.navigateBack), "Back"),
        .init(.workspace, "gf", .app(.navigateForward), "Forward"),
        .init(.workspace, "gp", .quick(.previousSpace), "Previous Space"),
        .init(.workspace, "gm", .app(.usage), "Plan usage"),
        .init(.workspace, "ga", .quick(.archivedSessions), "Archived sessions"),
        .init(.workspace, "g,", .quick(.settings), "Settings"),
    ]

    private static let sessions: [QuickBinding] = [
        // `f` was Find session: a key saved for that must not become this one's.
        .init(.surface(.sessions), "f", .quick(.clickByLetter), "Click by letter…", savedAs: "click"),
        .init(.surface(.sessions), "[", .quick(.previousPrompt), "Previous prompt"),
        .init(.surface(.sessions), "]", .quick(.nextPrompt), "Next prompt"),
        .init(.surface(.sessions), "z", .quick(.foldWork), "Fold or unfold work"),
        .init(.surface(.sessions), "u", .app(.nextUnread), "Next unread"),
        .init(.surface(.sessions), "r", .app(.reviewChanges), "Review changes"),
        .init(.surface(.sessions), "m", .app(.modelPicker), "Model…"),
        .init(.surface(.sessions), "a", .app(.insertFile), "Attach file…"),
        .init(.surface(.sessions), "d", .app(.toggleShell), "Shell drawer"),
        .init(.surface(.sessions), "y", .app(.forkSession), "Fork session…"),
        .init(.surface(.sessions), "q", .quick(.sideChat), "Side question"),
        .init(.surface(.sessions), "v", .app(.dictate), "Voice dictation", savedAs: "dictate"),
        .init(.surface(.sessions), "o", .app(.openInEditor), "Open in editor"),
        .init(.surface(.sessions), "b", .quick(.openFork), "Open background fork"),
        .init(.surface(.sessions), ",", .app(.previousAgent), "Previous agent"),
        .init(.surface(.sessions), ".", .app(.nextAgent), "Next agent"),
        .init(.surface(.sessions), "0", .quick(.mainAgent), "Main agent"),

        .init(.surface(.sessions), "ii", .app(.toggleInspector), "Show or hide"),
        .init(.surface(.sessions), "ip", .app(.togglePlan), "Plan", savedAs: "v"),
        .init(.surface(.sessions), "if", .app(.inspectorFiles), "Files"),
        .init(.surface(.sessions), "ia", .app(.inspectorActivity), "Activity"),
        .init(.surface(.sessions), "ib", .app(.toggleLiveBrowser), "Browser"),
        .init(.surface(.sessions), "ig", .app(.inspectorApps), "Apps"),
        .init(.surface(.sessions), "io", .app(.quickOpenFile), "Open file by name…"),
        .init(.surface(.sessions), "it", .app(.conversationTree), "Conversation tree"),
        .init(.surface(.sessions), "ie", .app(.expandInspector), "Expand"),

        .init(.surface(.sessions), "ek", .app(.effortUp), "More effort"),
        .init(.surface(.sessions), "ej", .app(.effortDown), "Less effort"),
        .init(.surface(.sessions), "et", .app(.toggleThinking), "Show or hide"),
    ]

    private static let terminal: [QuickBinding] = [
        .init(.surface(.terminal), "a", .quick(.newTerminalTab), "New tab"),
        .init(.surface(.terminal), "]", .quick(.nextTerminalTab), "Next tab"),
        .init(.surface(.terminal), "[", .quick(.previousTerminalTab), "Previous tab"),
        .init(.surface(.terminal), "f", .quick(.findInTerminal), "Find in output"),
        .init(.surface(.terminal), "F", .quick(.clickByLetter), "Click by letter…"),
        .init(.surface(.terminal), "d", .app(.toggleShell), "Dock or hide"),
        .init(.surface(.terminal), "q", .quick(.closeTerminalTab), "Close tab"),
    ]

    private static let board: [QuickBinding] = [
        .init(.surface(.board), "a", .app(.quickAddTask), "New task…"),
        .init(.surface(.board), "r", .quick(.boardRun), "Start task…"),
        .init(.surface(.board), "e", .quick(.boardEdit), "Edit task…"),
        .init(.surface(.board), "d", .quick(.boardDone), "Mark done"),
        .init(.surface(.board), "f", .quick(.boardFilter), "Filter cards"),
        .init(.surface(.board), "F", .quick(.clickByLetter), "Click by letter…"),
        .init(.surface(.board), "i", .quick(.boardInbox), "Jump to Inbox"),
        .init(.surface(.board), "m", .quick(.boardSummarize), "Summarize Inbox"),
        .init(.surface(.board), "y", .quick(.boardCopyID), "Copy task ID"),
        .init(.surface(.board), "]", .quick(.boardNextProject), "Next project"),
        .init(.surface(.board), "[", .quick(.boardPreviousProject), "Previous project"),
    ]

    // MARK: Lookup

    /// Changed bindings by `QuickBinding.id`; an empty string leaves one without keys.
    var overrides: [String: String] = [:]

    func keys(for binding: QuickBinding) -> String { overrides[binding.id] ?? binding.defaultKeys }

    enum Match: Equatable {
        case command(QuickBinding)
        case group(QuickGroup)
    }

    /// What `keys` means while `surface` has focus. Workspace keys win, so they mean the
    /// same thing everywhere.
    func match(_ keys: String, surface: WorkspaceSurface) -> Match? {
        for scope in [QuickScope.workspace, .surface(surface)] {
            if let binding = Self.defaults.first(where: { $0.scope == scope && self.keys(for: $0) == keys }) {
                return .command(binding)
            }
            if let group = Self.groups.first(where: { $0.scope == scope && $0.keys == keys }) { return .group(group) }
        }
        return nil
    }

    /// The bindings one key past `prefix` in `scope`, in their listed order.
    func bindings(after prefix: String, in scope: QuickScope) -> [QuickBinding] {
        Self.defaults.filter {
            let keys = keys(for: $0)
            return $0.scope == scope && keys.count == prefix.count + 1 && keys.hasPrefix(prefix)
        }
    }

    func groups(after prefix: String, in scope: QuickScope) -> [QuickGroup] {
        Self.groups.filter {
            $0.scope == scope && $0.keys.count == prefix.count + 1 && $0.keys.hasPrefix(prefix)
        }
    }

    /// The shortest sequence for a command, to show beside its chord. One that works from
    /// anywhere is worth learning before a surface's own.
    func sequence(for command: QuickCommand) -> String? {
        let bound = Self.defaults.filter { $0.command == command && !self.keys(for: $0).isEmpty }
        let anywhere = bound.filter { $0.scope == .workspace }
        return (anywhere.isEmpty ? bound : anywhere)
            .map { keys(for: $0) }
            .min { $0.count < $1.count }
    }

    static func overlaps(_ first: QuickScope, _ second: QuickScope) -> Bool {
        first == second || first == .workspace || second == .workspace
    }

    /// Why `keys` can't be given to `binding`, or nil if they can.
    func problem(with keys: String, for binding: QuickBinding, ignoring: Set<String> = []) -> String? {
        if keys.isEmpty { return nil }
        guard keys.count <= Self.maximumLength,
              keys.allSatisfy({ $0.isASCII && !$0.isWhitespace && $0.asciiValue ?? 0 > 32 }) else {
            return "Use one to \(Self.maximumLength) letters, digits or symbols"
        }
        if let used = keys.first(where: Self.reserved.contains) { return "\(used) is used by the panel" }
        if keys.last?.isNumber == true, ["g", "wn"].contains(keys.dropLast()) { return "Digits there choose a Space" }
        if keys.count == 1, keys != "0", keys.first?.isNumber == true { return "Digits choose an editor" }
        // Another scope matters only if both can be live at once.
        let overlapping = QuickScope.all.filter { Self.overlaps($0, binding.scope) }
        if let taken = Self.defaults.first(where: {
            $0.id != binding.id && !ignoring.contains($0.id)
                && overlapping.contains($0.scope) && self.keys(for: $0) == keys
        }) {
            if case .app(let action) = taken.command, let item = action.pageExtension {
                return "Kept for \(taken.title), in the \(item.title) extension"
            }
            return "Already used by \(taken.title) (\(taken.scope.title))"
        }
        if let group = Self.groups.first(where: { overlapping.contains($0.scope) && $0.keys == keys }) {
            return "Opens \(group.title)"
        }
        if keys.hasPrefix(Self.customPrefix) { return "\(Self.customPrefix) is for commands added with /bind" }
        if keys.count > 1 {
            let prefix = String(keys.dropLast())
            guard Self.groups.contains(where: {
                $0.keys == prefix && ($0.scope == binding.scope || $0.scope == .workspace)
            }) else { return "No group starts with \(prefix)" }
        }
        return nil
    }
}

/// The modifier whose tap starts Quick Keys.
enum QuickTrigger: String, CaseIterable, Identifiable {
    case control, command, option, shift, off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .control: "Control (⌃)"
        case .command: "Command (⌘)"
        case .option: "Left Option (⌥)"
        case .shift: "Shift (⇧)"
        case .off: "Off"
        }
    }

    var symbol: String {
        switch self {
        case .control: "⌃"
        case .command: "⌘"
        case .option: "⌥"
        case .shift: "⇧"
        case .off: ""
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .control: .control
        case .command: .command
        case .option: .option
        case .shift: .shift
        case .off: []
        }
    }

    /// Left ⌥ only. Dictation can share the key: that takes a hold, this a tap.
    var keyCodes: Set<UInt16> {
        switch self {
        case .control: [59, 62]
        case .command: [54, 55]
        case .option: [58]
        case .shift: [56, 60]
        case .off: []
        }
    }
}

/// Tells a modifier tapped on its own from one held for a shortcut, a click or a scroll.
struct ModifierTap {
    /// Up to where holding the key starts dictation, so letting go always does one or the other.
    static let longestTap: TimeInterval = 0.4

    var trigger: QuickTrigger
    private var pressedAt: TimeInterval?

    init(trigger: QuickTrigger) { self.trigger = trigger }

    /// A modifier went down or up. How long it was held, when that completes a tap.
    mutating func flagsChanged(
        keyCode: UInt16, flags: NSEvent.ModifierFlags, at time: TimeInterval, longest: TimeInterval = longestTap
    ) -> TimeInterval? {
        let held = flags.intersection([.command, .option, .control, .shift, .function])
        if trigger != .off, trigger.keyCodes.contains(keyCode), held == trigger.flag, pressedAt == nil {
            pressedAt = time
            return nil
        }
        defer { pressedAt = nil }
        guard held.isEmpty, trigger.keyCodes.contains(keyCode), let pressedAt else { return nil }
        let duration = time - pressedAt
        return duration < longest ? duration : nil
    }

    /// A key, click or scroll arrived: the modifier is being used for something.
    mutating func cancel() { pressedAt = nil }
}

/// Quick Keys' settings, in `UserDefaults`.
final class QuickKeysStore: ObservableObject {
    static let shared = QuickKeysStore()

    enum Key {
        static let trigger = "PCodeQuickKeysTrigger"
        static let delay = "PCodeQuickKeysDelay"
        static let hints = "PCodeQuickKeysHints"
        static let bindings = "PCodeQuickKeysBindings"
    }

    static let defaultDelay = 0.2
    private let defaults: UserDefaults

    @Published var trigger: QuickTrigger { didSet { defaults.set(trigger.rawValue, forKey: Key.trigger) } }
    /// Seconds before the panel shows, so a sequence typed from memory never flashes it.
    @Published var delay: Double { didSet { defaults.set(delay, forKey: Key.delay) } }
    /// The title bar button and the Board's key line.
    @Published var showsHints: Bool { didSet { defaults.set(showsHints, forKey: Key.hints) } }
    @Published private(set) var map: QuickKeyMap

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        trigger = defaults.string(forKey: Key.trigger).flatMap(QuickTrigger.init(rawValue:)) ?? .control
        delay = min(2, max(0, defaults.object(forKey: Key.delay) as? Double ?? Self.defaultDelay))
        showsHints = defaults.object(forKey: Key.hints) as? Bool ?? true
        map = Self.map(from: defaults.dictionary(forKey: Key.bindings) as? [String: String] ?? [:])
    }

    /// Saved changes that still make sense. A saved key beats a newly added default on the
    /// same key (leaving the newcomer unbound); an unknown id or a clash between saved keys
    /// falls back to the default.
    static func map(from saved: [String: String]) -> QuickKeyMap {
        var map = QuickKeyMap()
        for binding in QuickKeyMap.defaults { map.overrides[binding.id] = saved[binding.id] }
        let untouched = Set(QuickKeyMap.defaults.map(\.id)).subtracting(map.overrides.keys)
        for binding in QuickKeyMap.defaults where map.overrides[binding.id] != nil {
            let keys = map.keys(for: binding)
            guard !keys.isEmpty, map.problem(with: keys, for: binding, ignoring: untouched) == nil else { continue }
            for other in QuickKeyMap.defaults where untouched.contains(other.id)
                && QuickKeyMap.overlaps(binding.scope, other.scope) && other.defaultKeys == keys {
                map.overrides[other.id] = ""
            }
        }
        // Judged together, so two bindings that swapped keys both stay.
        for binding in QuickKeyMap.defaults where map.overrides[binding.id] != nil {
            if map.problem(with: map.keys(for: binding), for: binding) != nil { map.overrides[binding.id] = nil }
        }
        return map
    }

    /// Give `binding` these keys ("" for none). Returns why not, or nil once saved.
    @discardableResult
    func set(_ keys: String, for binding: QuickBinding) -> String? {
        if let problem = map.problem(with: keys, for: binding) { return problem }
        map.overrides[binding.id] = keys == binding.defaultKeys ? nil : keys
        defaults.set(map.overrides, forKey: Key.bindings)
        return nil
    }

    func resetBindings() {
        map.overrides = [:]
        defaults.removeObject(forKey: Key.bindings)
    }

    /// How to start, for a hint: `⌃`, else the shortcut's chord; nil if neither is set.
    var triggerLabel: String? {
        trigger == .off ? ShortcutAction.quickKeys.hint : trigger.symbol
    }

    /// `tap ⌃, W S`: "⌃ W S" would read as a chord to hold. Nil if the action has no sequence.
    func label(for command: QuickCommand) -> String? {
        guard let start = triggerLabel, let keys = map.sequence(for: command) else { return nil }
        return (trigger == .off ? start : "tap \(start)") + ", " + keys.map(Self.keyLabel).joined(separator: " ")
    }

    /// A key as its keycap draws it. Shifted letters say so, since plain ones are drawn in capitals.
    static func keyLabel(_ key: Character) -> String {
        key.isUppercase ? "⇧\(key)" : key.uppercased()
    }
}
