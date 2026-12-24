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

/// Settings › Keyboard Shortcuts › Global: one hotkey per workspace space that
/// works from any app, bringing Pcode forward on that space (the same route as
/// `pcode://space/<name>`). Saved in `UserDefaults["PCodeGlobalHotkeys"]` as
/// `{space: hotkey}`; none are bound by default. Registered with Carbon's
/// `RegisterEventHotKey`, which needs no Accessibility permission.
@MainActor
final class GlobalHotkeys: ObservableObject {
    static let shared = GlobalHotkeys()
    static let defaultsKey = "PCodeGlobalHotkeys"
    nonisolated private static let signature: OSType = 0x5043_4F44  // 'PCOD'

    @Published private(set) var hotkeys: [WorkspaceSurface: GlobalHotkey] = [:]
    /// Spaces whose hotkey macOS refused, usually because another app holds it.
    @Published private(set) var failed: Set<WorkspaceSurface> = []

    private let defaults: UserDefaults
    /// False in tests: persistence only, no system-wide registration.
    private let live: Bool
    private var refs: [WorkspaceSurface: EventHotKeyRef] = [:]
    /// While a Settings recorder listens: a registered hotkey would take its keys first.
    var suspended = false {
        didSet { if suspended != oldValue { apply() } }
    }
    private var handler: EventHandlerRef?
    /// Overridable for tests; by default opens the space like its URL does.
    var onPress: (WorkspaceSurface) -> Void = { space in
        SystemURLHandler.shared.open(URL(string: "pcode://space/\(space.rawValue)")!, fromSelf: false)
    }

    init(defaults: UserDefaults = .standard, live: Bool = true) {
        self.defaults = defaults
        self.live = live
        hotkeys = Self.load(from: defaults)
    }

    func hotkey(for space: WorkspaceSurface) -> GlobalHotkey? { hotkeys[space] }

    /// Bind `space` to `hotkey` (nil unbinds it) and register the change at once.
    func set(_ hotkey: GlobalHotkey?, for space: WorkspaceSurface) {
        hotkeys[space] = hotkey
        save()
        apply()
    }

    /// Spaces other than `space` bound to the same chord.
    func conflicts(for space: WorkspaceSurface) -> [WorkspaceSurface] {
        guard let mine = hotkeys[space] else { return [] }
        return WorkspaceSurface.allCases.filter { $0 != space && hotkeys[$0]?.binding == mine.binding }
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
                      let space = GlobalHotkeys.space(forID: id.id)
                else { return OSStatus(eventNotHandledErr) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { GlobalHotkeys.shared.onPress(space) }
                }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        apply()
    }

    /// Re-register everything: simpler than diffing three hotkeys.
    private func apply() {
        guard live, handler != nil else { return }
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs = [:]
        guard !suspended else { return }
        var refused: Set<WorkspaceSurface> = []
        // Two spaces on one chord: only the first registers, and the UI flags the clash.
        var taken: Set<[UInt32]> = []
        for space in WorkspaceSurface.allCases {
            guard let hotkey = hotkeys[space], taken.insert(hotkey.binding).inserted else { continue }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(hotkey.keyCode), hotkey.carbonModifiers,
                EventHotKeyID(signature: Self.signature, id: Self.id(for: space)),
                // Exclusive, so a chord another app already holds fails here and Settings says so.
                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
            if status == noErr, let ref { refs[space] = ref } else { refused.insert(space) }
        }
        failed = refused
    }

    nonisolated static func id(for space: WorkspaceSurface) -> UInt32 {
        UInt32(WorkspaceSurface.allCases.firstIndex(of: space)! + 1)
    }

    nonisolated static func space(forID id: UInt32) -> WorkspaceSurface? {
        let index = Int(id) - 1
        return WorkspaceSurface.allCases.indices.contains(index) ? WorkspaceSurface.allCases[index] : nil
    }

    private func save() {
        let raw = Dictionary(uniqueKeysWithValues: hotkeys.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    static func load(from defaults: UserDefaults) -> [WorkspaceSurface: GlobalHotkey] {
        guard let data = defaults.data(forKey: defaultsKey),
              let raw = try? JSONDecoder().decode([String: GlobalHotkey].self, from: data)
        else { return [:] }
        var result: [WorkspaceSurface: GlobalHotkey] = [:]
        for (id, hotkey) in raw {
            // Unknown spaces come from another build; hand-edited chords must still be safe.
            guard let space = WorkspaceSurface(rawValue: id), hotkey.shortcut.isUsable, hotkey.isSafe else { continue }
            result[space] = hotkey
        }
        return result
    }
}
