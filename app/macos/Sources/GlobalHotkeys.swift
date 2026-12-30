import AppKit
import Carbon.HIToolbox
import Combine

/// A system-wide chord: the recorded shortcut (for its label) plus the physical
/// key code Carbon registers, since a hotkey is bound to a key, not a character.
struct GlobalHotkey: Codable, Equatable {
    var shortcut: Shortcut
    var keyCode: UInt16

    /// Carbon's modifier mask for `RegisterEventHotKey`.
    var carbonModifiers: UInt32 {
        var mods: UInt32 = 0
        if shortcut.command { mods |= UInt32(cmdKey) }
        if shortcut.option { mods |= UInt32(optionKey) }
        if shortcut.control { mods |= UInt32(controlKey) }
        if shortcut.shift { mods |= UInt32(shiftKey) }
        return mods
    }

    /// What Carbon binds: the physical key and modifiers, not the label's character.
    var binding: [UInt32] { [UInt32(keyCode), carbonModifiers] }

    /// Two of ⌘⌥⌃, so a global chord can't take a standard key like ⌘C or ⌘W
    /// from every app.
    var isSafe: Bool {
        [shortcut.command, shortcut.option, shortcut.control].filter { $0 }.count >= 2
    }
}

/// What a global hotkey does.
enum GlobalAction: Hashable, CaseIterable {
    /// Bring Pcode forward on a space, the same route as `pcode://space/<name>`.
    case space(WorkspaceSurface)
    /// Open the waiting question, or fold it again (`QuestionShortcut`).
    case question
    /// Take a screenshot into the open session's draft (`ScreenshotShortcut`).
    case screenshot

    static let allCases = WorkspaceSurface.allCases.map(Self.space) + [.question, .screenshot]

    /// Its key in the saved hotkeys.
    var id: String {
        switch self {
        case .space(let space): space.rawValue
        case .question: "question"
        case .screenshot: "screenshot"
        }
    }

    var title: String {
        switch self {
        case .space(let space): "Show \(space.rawValue.capitalized)"
        case .question: "Answer Question"
        case .screenshot: "Take Screenshot"
        }
    }

    /// Return, because it is the same physical key on every layout. ⌃⌘Return is Merge & Complete.
    /// The screenshot is macOS's own ⇧⌘4 with ⌥.
    var defaultHotkey: GlobalHotkey? {
        switch self {
        case .space: nil
        case .question: GlobalHotkey(shortcut: Shortcut(Shortcut.returnKey, [.command, .option]), keyCode: 36)
        case .screenshot: GlobalHotkey(shortcut: Shortcut("4", [.command, .option, .shift]), keyCode: 21)
        }
    }

    /// The in-app shortcut that does the same thing, so may share its keys.
    var inAppAction: ShortcutAction? {
        if case .space(let space) = self { space.showAction } else { nil }
    }

    /// Not while the page's extension is off: the hotkey is kept, but not taken from other apps.
    @MainActor var isOffered: Bool { inAppAction?.isOffered ?? true }
}

/// Settings › Keyboard Shortcuts › Global: hotkeys that work from any app. Saved in
/// `UserDefaults["PCodeGlobalHotkeys"]` as `{action: hotkey}`. Registered with Carbon's
/// `RegisterEventHotKey`, which needs no Accessibility permission.
@MainActor
final class GlobalHotkeys: ObservableObject {
    static let shared = GlobalHotkeys()
    static let defaultsKey = "PCodeGlobalHotkeys"
    /// Actions whose default hotkey the user removed.
    static let removedKey = "PCodeGlobalHotkeysRemoved"
    nonisolated private static let signature: OSType = 0x5043_4F44  // 'PCOD'

    @Published private(set) var hotkeys: [GlobalAction: GlobalHotkey] = [:]
    /// Actions whose hotkey macOS refused, usually because another app holds it.
    @Published private(set) var failed: Set<GlobalAction> = []

    /// The keys that open the waiting question right now: nil when macOS refused them.
    @Published private(set) var questionShortcut: Shortcut?
    /// Its hotkey is only taken from other apps while there is a question to open.
    var questionWaiting = false {
        didSet { if questionWaiting != oldValue { apply() } }
    }

    private let defaults: UserDefaults
    /// False in tests: persistence only, no system-wide registration.
    private let live: Bool
    private var refs: [GlobalAction: EventHotKeyRef] = [:]
    /// While a Settings recorder listens: a registered hotkey would take its keys first.
    var suspended = false {
        didSet { if suspended != oldValue { apply() } }
    }
    private static let isTestLaunch = ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil
    private var handler: EventHandlerRef?
    private var extensionsObserver: AnyCancellable?
    /// Overridable for tests.
    var onPress: (GlobalAction) -> Void = { action in
        switch action {
        case .space(let space): SystemURLHandler.shared.open(URL(string: "pcode://space/\(space.rawValue)")!)
        case .question: QuestionShortcut.shared.press()
        case .screenshot: ScreenshotShortcut.shared.press()
        }
    }

    init(defaults: UserDefaults = .standard, live: Bool = true) {
        self.defaults = defaults
        self.live = live
        hotkeys = Self.load(from: defaults)
    }

    func hotkey(for action: GlobalAction) -> GlobalHotkey? { hotkeys[action] }

    /// Whether `action` differs from its built-in default hotkey.
    func isCustomized(_ action: GlobalAction) -> Bool {
        hotkeys[action] != action.defaultHotkey
    }

    /// Whether any global hotkey differs from its built-in default.
    var hasCustomizations: Bool {
        GlobalAction.allCases.contains { isCustomized($0) }
    }

    /// Bind `action` to `hotkey` (nil unbinds it) and register the change at once.
    func set(_ hotkey: GlobalHotkey?, for action: GlobalAction) {
        hotkeys[action] = hotkey
        save()
        apply()
    }

    /// Return `action` to its built-in default hotkey and register the change at once.
    func reset(_ action: GlobalAction) {
        set(action.defaultHotkey, for: action)
    }

    /// Return every global hotkey to its built-in default and re-register.
    func resetAll() {
        var defaultsMap: [GlobalAction: GlobalHotkey] = [:]
        for action in GlobalAction.allCases {
            if let hotkey = action.defaultHotkey {
                defaultsMap[action] = hotkey
            }
        }
        hotkeys = defaultsMap
        defaults.removeObject(forKey: Self.defaultsKey)
        defaults.removeObject(forKey: Self.removedKey)
        apply()
    }

    /// Actions other than `action` bound to the same chord.
    func conflicts(for action: GlobalAction) -> [GlobalAction] {
        guard let mine = hotkeys[action] else { return [] }
        return GlobalAction.allCases.filter { $0 != action && $0.isOffered && hotkeys[$0]?.binding == mine.binding }
    }

    /// Install the Carbon handler and register the saved hotkeys. Called at launch.
    func start() {
        // The test host shares the debug bundle's settings: don't grab keys system-wide.
        guard live, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr, id.signature == GlobalHotkeys.signature,
                      let action = GlobalHotkeys.action(forID: id.id)
                else { return OSStatus(eventNotHandledErr) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { GlobalHotkeys.shared.onPress(action) }
                }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        apply()
        // `$added` publishes before it is stored.
        extensionsObserver = ExtensionStore.shared.$added.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
    }

    /// Try again for chords another copy of Pcode held until it quit.
    func retry() { apply() }

    /// Re-register everything: simpler than diffing a handful of hotkeys.
    private func apply() {
        guard live, handler != nil else { return }
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs = [:]
        defer { questionShortcut = refs[.question] == nil ? nil : hotkeys[.question]?.shortcut }
        guard !suspended else { return }
        var refused: Set<GlobalAction> = []
        // Two actions on one chord: only the first registers, and the UI flags the clash.
        var taken: Set<[UInt32]> = []
        for action in GlobalAction.allCases where action.isOffered {
            guard let hotkey = hotkeys[action], taken.insert(hotkey.binding).inserted else { continue }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(hotkey.keyCode), hotkey.carbonModifiers,
                EventHotKeyID(signature: Self.signature, id: Self.id(for: action)),
                // Exclusive, so a chord another app already holds fails here and Settings says so.
                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
            guard status == noErr, let ref else {
                refused.insert(action)
                continue
            }
            if (action == .question && !questionWaiting) || (action == .screenshot && Self.isTestLaunch) {
                // Only tried, so Settings can say it is taken before a question finds out, and a
                // build an agent launched never holds the user's screenshot keys.
                UnregisterEventHotKey(ref)
            } else {
                refs[action] = ref
            }
        }
        failed = refused
    }

    nonisolated static func id(for action: GlobalAction) -> UInt32 {
        UInt32(GlobalAction.allCases.firstIndex(of: action)! + 1)
    }

    nonisolated static func action(forID id: UInt32) -> GlobalAction? {
        let index = Int(id) - 1
        return GlobalAction.allCases.indices.contains(index) ? GlobalAction.allCases[index] : nil
    }

    private func save() {
        let raw = Dictionary(uniqueKeysWithValues: hotkeys.map { ($0.key.id, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { defaults.set(data, forKey: Self.defaultsKey) }
        defaults.set(
            GlobalAction.allCases.filter { $0.defaultHotkey != nil && hotkeys[$0] == nil }.map(\.id),
            forKey: Self.removedKey)
    }

    static func load(from defaults: UserDefaults) -> [GlobalAction: GlobalHotkey] {
        let saved = defaults.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: GlobalHotkey].self, from: $0) } ?? [:]
        let removed = defaults.stringArray(forKey: removedKey) ?? []
        var result: [GlobalAction: GlobalHotkey] = [:]
        // Ids it doesn't know come from another build.
        for action in GlobalAction.allCases {
            // Hand-edited chords must still be safe.
            if let hotkey = saved[action.id], hotkey.shortcut.isUsable, hotkey.isSafe {
                result[action] = hotkey
            } else if !removed.contains(action.id) {
                result[action] = action.defaultHotkey
            }
        }
        return result
    }
}
