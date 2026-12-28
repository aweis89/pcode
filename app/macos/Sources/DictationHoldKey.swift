import AppKit
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI
import WebKit

/// A modifier held by itself to talk (Settings › Speech).
enum DictationHoldKey: String, CaseIterable, Identifiable {
    /// The Quick Keys key (⌃ unless changed): a tap opens Quick Keys, a hold talks.
    case quickKeys
    /// Either ⌥ key. Saved under its first name, from when only the right one counted.
    case option = "rightOption"
    /// The right one only: the left ⌘ is held for too many shortcuts.
    case rightCommand
    case function
    case off

    var id: String { rawValue }

    func label(trigger: QuickTrigger) -> String {
        switch self {
        case .quickKeys: trigger == .off ? "Same as Quick Keys (off)" : "Same as Quick Keys (\(trigger.symbol))"
        case .option: "Option (⌥)"
        case .rightCommand: "Right Command (⌘)"
        case .function: "Fn / Globe"
        case .off: "Off"
        }
    }

    /// The short name used in sentences ("hold ⌥"); empty when there is no key.
    func shortLabel(trigger: QuickTrigger) -> String {
        switch self {
        case .quickKeys: trigger.symbol
        case .option: "⌥"
        case .rightCommand: "Right ⌘"
        case .function: "Fn"
        case .off: ""
        }
    }

    /// Nil when there is nothing to hold.
    nonisolated func modifier(trigger: QuickTrigger) -> HoldModifier? {
        switch self {
        case .quickKeys: trigger == .off ? nil : HoldModifier(keyCodes: trigger.keyCodes, flag: trigger.flag)
        case .option: HoldModifier(keyCodes: [58, 61], flag: .option)
        case .rightCommand: HoldModifier(keyCodes: [54], flag: .command)
        case .function: HoldModifier(keyCodes: [63], flag: .function)
        case .off: nil
        }
    }

    /// How long the key must be held alone before it counts. ⌃ and friends start most
    /// shortcuts, so sharing one takes a more deliberate hold.
    nonisolated var threshold: TimeInterval { self == .quickKeys ? ModifierTap.longestTap : 0.25 }

    /// The longest press of the Quick Keys key that is a tap: shorter when this is that same
    /// key under its own name, which talks sooner.
    nonisolated func longestTap(trigger: QuickTrigger) -> TimeInterval {
        guard let held = modifier(trigger: trigger), !held.keyCodes.isDisjoint(with: trigger.keyCodes)
        else { return ModifierTap.longestTap }
        return min(ModifierTap.longestTap, threshold)
    }

    /// How long after engaging another key or click still makes it a (slow) shortcut.
    nonisolated var chordGrace: TimeInterval { self == .quickKeys ? 1 : 0.4 }

    /// Whether it can be listened for in other apps. The Quick Keys key is held there all
    /// the time, in terminals above all.
    nonisolated var worksEverywhere: Bool { self != .quickKeys && self != .off }
}

/// The physical keys behind a hold key, and how to read them from event flags.
struct HoldModifier: Equatable {
    /// The virtual key codes that count (a `flagsChanged` event's `keyCode`).
    let keyCodes: Set<UInt16>
    /// Set while either side of the key is down.
    let flag: NSEvent.ModifierFlags

    /// The device bit saying which side is down, by key code (`NX_DEVICELALTKEYMASK` and
    /// friends); Fn has none.
    nonisolated private static let sideBits: [UInt16: UInt] = [
        59: 0x1, 62: 0x2000, 56: 0x2, 60: 0x4, 58: 0x20, 61: 0x40, 55: 0x08, 54: 0x10,
    ]

    /// The device bits of both sides of this key.
    nonisolated private var bothSides: UInt {
        if flag == .control { return 0x2001 }
        if flag == .shift { return 0x6 }
        if flag == .option { return 0x60 }
        if flag == .command { return 0x18 }
        return 0
    }

    /// Whether the event flags say `keyCode` went down, not up. Without any side bits the
    /// shared flag has to do.
    nonisolated func isPress(keyCode: UInt16, rawFlags: UInt) -> Bool {
        guard rawFlags & flag.rawValue != 0 else { return false }
        return rawFlags & bothSides == 0 || rawFlags & (Self.sideBits[keyCode] ?? 0) != 0
    }

    /// Whether the system-wide modifier state still has this key down, on either side:
    /// `flagsChanged` has already told the two apart.
    nonisolated func isDown(in systemFlags: UInt) -> Bool { systemFlags & flag.rawValue != 0 }

    /// True when a modifier besides `keyCode` is held in `rawFlags`: then the press is part of
    /// a chord (⇧ plus ⌥, both ⌘ keys), not a hold.
    nonisolated func othersHeld(with keyCode: UInt16, in rawFlags: UInt) -> Bool {
        let others = NSEvent.ModifierFlags([.shift, .control, .option, .command, .function]).subtracting(flag)
        return !NSEvent.ModifierFlags(rawValue: rawFlags).isDisjoint(with: others)
            || rawFlags & bothSides & ~(Self.sideBits[keyCode] ?? 0) != 0
    }
}

/// Turns one key's presses into hold-to-talk. A press only counts once it has been held
/// its key's `threshold`, with nothing else pressed, so a quick tap, ⌥E or ⌥-click never
/// starts dictation; releasing after that finishes it. Another key, click or modifier soon
/// after engaging (a slow ⌘C) cancels instead: it was a chord after all.
struct HoldKeyTracker: Equatable {
    enum Output: Equatable {
        case none
        /// The key went down cleanly: call `tick` once `threshold` has passed.
        case arm
        /// Held long enough: start dictating.
        case engage
        /// Let go after engaging: finish.
        case release
        /// Something else was pressed just after engaging: cancel the dictation.
        case cancel
    }

    let key: DictationHoldKey
    let modifier: HoldModifier?
    private(set) var pressedAt: TimeInterval?
    /// Which key is down, where either side counts.
    private var pressedCode: UInt16?
    private(set) var spoiled = false
    private(set) var engaged = false
    private(set) var engagedAt: TimeInterval?

    init(key: DictationHoldKey, trigger: QuickTrigger = .control) {
        self.key = key
        modifier = key.modifier(trigger: trigger)
    }

    mutating func localInput(_ event: NSEvent, at time: TimeInterval) -> Output {
        // A flick coasts on after the fingers lift; that isn't scrolling with the key held.
        if event.type == .scrollWheel, !event.momentumPhase.isEmpty { return .none }
        // AppKit raises an exception for keyCode on mouse, scroll and system events.
        guard event.type == .flagsChanged else { return otherInput(at: time) }
        return flagsChanged(keyCode: event.keyCode, rawFlags: event.modifierFlags.rawValue, at: time)
    }

    mutating func flagsChanged(keyCode: UInt16, rawFlags: UInt, at time: TimeInterval) -> Output {
        guard let modifier else { return .none }
        // The other side joining in is a chord too.
        guard modifier.keyCodes.contains(keyCode), pressedCode == nil || pressedCode == keyCode else {
            return otherInput(at: time)
        }
        if modifier.isPress(keyCode: keyCode, rawFlags: rawFlags) {
            guard pressedAt == nil else { return .none }
            pressedAt = time
            pressedCode = keyCode
            engaged = false
            spoiled = modifier.othersHeld(with: keyCode, in: rawFlags)
            return spoiled ? .none : .arm
        }
        let wasEngaged = engaged
        reset()
        return wasEngaged ? .release : .none
    }

    /// Any other key, modifier or click while ours is down: a chord such as ⌥E. Once talking
    /// it only counts within the key's `chordGrace` of engaging, so typing while dictating is fine.
    mutating func otherInput(at time: TimeInterval) -> Output {
        guard pressedAt != nil else { return .none }
        guard engaged else {
            spoiled = true
            return .none
        }
        guard let engagedAt, time - engagedAt < key.chordGrace else { return .none }
        engaged = false
        spoiled = true
        self.engagedAt = nil
        return .cancel
    }

    /// Whether a key that went down at `time` makes this hold a shortcut after all. For keys
    /// macOS takes before the app sees them (⌃→ switches desktops).
    func isShortcut(keyDownAt time: TimeInterval) -> Bool {
        guard engaged, let engagedAt else { return false }
        return time > engagedAt && time - engagedAt < key.chordGrace
    }

    mutating func tick(at time: TimeInterval) -> Output {
        guard let pressedAt, !spoiled, !engaged, time - pressedAt >= key.threshold - 0.001 else { return .none }
        engaged = true
        engagedAt = time
        return .engage
    }

    mutating func reset() {
        pressedAt = nil
        pressedCode = nil
        spoiled = false
        engaged = false
        engagedAt = nil
    }
}

/// The hold key's settings, app-wide in `UserDefaults`.
@MainActor
final class DictationHoldKeyPreferences: ObservableObject {
    static let shared = DictationHoldKeyPreferences()

    enum Key {
        static let holdKey = "PCodeSpeechHoldKey"
        static let everywhere = "PCodeSpeechHoldKeyEverywhere"
    }

    private let defaults: UserDefaults

    @Published var holdKey: DictationHoldKey { didSet { defaults.set(holdKey.rawValue, forKey: Key.holdKey) } }
    /// Also listen while another app is in front (needs Input Monitoring).
    @Published var everywhere: Bool { didSet { defaults.set(everywhere, forKey: Key.everywhere) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        holdKey = defaults.string(forKey: Key.holdKey).flatMap(DictationHoldKey.init(rawValue:)) ?? .quickKeys
        everywhere = defaults.object(forKey: Key.everywhere) as? Bool ?? false
    }
}

/// Watches the hold key. While Pcode is in front a local monitor needs no permission;
/// with "Use in any app" on, a listen-only event tap (Input Monitoring) covers the time
/// another app is in front and opens the dictation panel (`DictationPanel`).
@MainActor
final class DictationHoldKeyMonitor: ObservableObject {
    static let shared = DictationHoldKeyMonitor()

    /// Whether macOS lets Pcode listen to keys in other apps.
    @Published private(set) var accessGranted = CGPreflightListenEventAccess()
    /// Whether the system-wide tap is installed and listening.
    @Published private(set) var listeningEverywhere = false

    private let prefs = DictationHoldKeyPreferences.shared
    private let quickKeys = QuickKeysStore.shared
    private var tracker = HoldKeyTracker(key: .off)
    private var localMonitor: Any?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    /// The running dictation began with the hold key, so letting go finishes it.
    private var startedByHold = false
    /// Runs while the key is down. Menus and other apps swallow the release, so the events
    /// alone could leave the microphone on.
    private var watch: Timer?
    /// What had the keyboard before a hold moved it to the composer.
    private weak var focusBefore: NSResponder?

    func start() {
        guard !started, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        started = true
        prefs.$holdKey.combineLatest(prefs.$everywhere, quickKeys.$trigger)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in self?.apply() }
            .store(in: &cancellables)
        // Access granted in System Settings takes effect when the user comes back.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.apply() }
            .store(in: &cancellables)
        // Without the tap, a release in another app is never seen: let go of the hold now.
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.lostKeyboard() }
            }
            .store(in: &cancellables)
    }

    private func lostKeyboard() {
        guard tap == nil else { return }
        letGo()
    }

    /// The hold is over, however it was noticed.
    private func letGo() {
        checkForShortcut()
        tracker.reset()
        stopWatch()
        end(cancelling: false)
    }

    /// Drops the recording if a key was pressed just after it began.
    private func checkForShortcut() {
        let now = ProcessInfo.processInfo.systemUptime
        let since = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        if tracker.isShortcut(keyDownAt: now - since), tracker.otherInput(at: now - since) == .cancel {
            end(cancelling: true)
        }
    }

    private func end(cancelling: Bool) {
        guard startedByHold else { return }
        startedByHold = false
        guard cancelling else { return Dictation.shared.finish() }
        Dictation.shared.cancel()
        // Before the shortcut is delivered: a slow ⌘C copies what was selected.
        if let view = focusBefore as? NSView, let window = view.window, window.firstResponder !== view {
            window.makeFirstResponder(view)
        }
    }

    private func updateWatch() {
        guard tracker.pressedAt != nil else { return stopWatch() }
        guard watch == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let monitor = DictationHoldKeyMonitor.shared
                let flags = UInt(CGEventSource.flagsState(.combinedSessionState).rawValue)
                if monitor.tracker.modifier?.isDown(in: flags) == true {
                    monitor.checkForShortcut()
                } else {
                    monitor.letGo()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }

    private func stopWatch() {
        watch?.invalidate()
        watch = nil
    }

    /// Show macOS's Input Monitoring prompt. macOS only prompts once, so later requests open
    /// the pane in System Settings instead.
    func requestAccess() {
        if CGPreflightListenEventAccess() {
            apply()
            return
        }
        let defaults = UserDefaults.standard
        let askedBefore = defaults.bool(forKey: Self.askedKey)
        defaults.set(true, forKey: Self.askedKey)
        if !CGRequestListenEventAccess(), askedBefore { Self.openInputMonitoringSettings() }
        apply()
    }

    private static let askedKey = "PCodeSpeechHoldKeyAskedListenAccess"

    static func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    private func apply() {
        let key = prefs.holdKey
        let wanted = HoldKeyTracker(key: key, trigger: quickKeys.trigger)
        QuickKeys.shared.longestTap = key.longestTap(trigger: quickKeys.trigger)
        if tracker.key != key || tracker.modifier != wanted.modifier {
            letGo()
            tracker = wanted
        }
        accessGranted = CGPreflightListenEventAccess()
        if wanted.modifier == nil {
            removeLocalMonitor()
        } else if localMonitor == nil {
            let events: NSEvent.EventTypeMask = [
                .flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .systemDefined,
            ]
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { event in
                MainActor.assumeIsolated {
                    // The tap handles events while another app (or the panel) is in front.
                    guard NSApp.isActive else { return }
                    let monitor = DictationHoldKeyMonitor.shared
                    let output = monitor.tracker.localInput(event, at: ProcessInfo.processInfo.systemUptime)
                    monitor.handle(output, global: false)
                }
                return event
            }
        }
        if key.worksEverywhere, prefs.everywhere, accessGranted {
            installTap()
        } else {
            removeTap()
        }
    }

    private func removeLocalMonitor() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
    }

    private func installTap() {
        guard tap == nil else { return }
        // 14 is NSEvent's system-defined type (media and brightness keys), which CGEventType lacks.
        let types: [UInt32] = [
            CGEventType.flagsChanged.rawValue, CGEventType.keyDown.rawValue, CGEventType.leftMouseDown.rawValue,
            CGEventType.rightMouseDown.rawValue, CGEventType.otherMouseDown.rawValue, CGEventType.scrollWheel.rawValue, 14,
        ]
        let mask = types.reduce(UInt64(0)) { $0 | (1 << UInt64($1)) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, _ in
                MainActor.assumeIsolated { DictationHoldKeyMonitor.shared.tapEvent(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil)
        else {
            listeningEverywhere = false
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port
        tapSource = source
        listeningEverywhere = true
    }

    private func removeTap() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
        listeningEverywhere = false
    }

    private func tapEvent(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        default:
            guard !NSApp.isActive else { return }
            // Still coasting after a flick, as in `localInput`.
            if type == .scrollWheel, event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0 { return }
            let now = ProcessInfo.processInfo.systemUptime
            let output = type == .flagsChanged
                ? tracker.flagsChanged(
                    keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                    rawFlags: UInt(event.flags.rawValue), at: now)
                : tracker.otherInput(at: now)
            handle(output, global: true)
        }
    }

    private func handle(_ output: HoldKeyTracker.Output, global: Bool) {
        updateWatch()
        switch output {
        case .arm:
            let key = tracker.key
            let pressedAt = tracker.pressedAt
            DispatchQueue.main.asyncAfter(deadline: .now() + key.threshold) { [weak self] in
                // The key may have been let go and pressed again since.
                guard let self, self.tracker.key == key, self.tracker.pressedAt == pressedAt else { return }
                // A release can go unseen (Pcode lost the keyboard, a stalled main thread):
                // only engage if the key really is still down.
                let flags = UInt(CGEventSource.flagsState(.combinedSessionState).rawValue)
                guard self.tracker.modifier?.isDown(in: flags) == true else {
                    self.tracker.reset()
                    return
                }
                // macOS keeps some shortcuts to itself (⌃→ switches desktops), so only the
                // modifier arrives here. Ask whether a key went down meanwhile.
                let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
                if sinceKey < key.threshold { _ = self.tracker.otherInput(at: ProcessInfo.processInfo.systemUptime) }
                if self.tracker.tick(at: ProcessInfo.processInfo.systemUptime) == .engage {
                    self.engage(global: global)
                }
            }
        case .release:
            end(cancelling: false)
        case .cancel:
            end(cancelling: true)
        case .none, .engage:
            break
        }
    }

    private func engage(global: Bool) {
        let dictation = Dictation.shared
        guard SpeechPreferences.shared.enabled, Dictation.isSupported, dictation.phase == .idle else { return }
        if !global, Self.workerSelected(
            responder: NSApp.keyWindow?.firstResponder,
            pane: WorkspaceController.existing?.workspace.selectedPane) { return }
        if tracker.key == .quickKeys {
            guard Self.canShareQuickKey(
                responder: NSApp.keyWindow?.firstResponder, window: NSApp.keyWindow,
                workspace: WorkspaceController.existing?.workspace) else { return }
            // A tap just before may have opened the panel, which would take the next keys.
            QuickKeys.shared.end()
        }
        // Without access the start would ask for it or open System Settings, too much for a key
        // held this often, and by people who never meant to talk. The microphone button and the
        // Dictate shortcut ask; from then on the hold works.
        if tracker.key == .quickKeys, AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { return }
        // The microphone prompt would outlast the hold: ask now, dictate on the next hold.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        }
        startedByHold = true
        focusBefore = global ? nil : NSApp.keyWindow?.firstResponder
        if !global, let composer = Self.focusedComposer() {
            dictation.start(composer)
        } else {
            DictationPanel.shared.present(dictate: true)
        }
    }

    /// Dictating gives the composer the keyboard, so a slow ⌃C meant for a shell, a page or a
    /// search field must not start it: only a composer, or Sessions with no text in use.
    static func canShareQuickKey(responder: NSResponder?, window: NSWindow?, workspace: Workspace?) -> Bool {
        if let editor = responder as? ComposerTextView { return editor.dictationTarget != nil }
        guard let workspace, let window, workspace.window === window else { return false }
        var view = responder as? NSView
        while let current = view {
            // A field being edited, or a page in the inspector's browser.
            if current is NSText || current is WKWebView { return false }
            view = current.superview
        }
        return workspace.quickSurface == .sessions
    }

    /// A worker editor (possibly Alongside) must never fall through to Main's saved draft.
    static func workerSelected(responder: NSResponder?, pane: SessionPane?) -> Bool {
        if let editor = responder as? ComposerTextView { return editor.dictationTarget == nil }
        return pane?.activeAgentsUI.selectedAgentID != nil
    }

    /// The composer that has the keyboard, else the selected session's in the front window.
    static func focusedComposer() -> (any DictationTarget)? {
        guard let window = NSApp.keyWindow else { return nil }
        if let editor = window.firstResponder as? ComposerTextView, let target = editor.dictationTarget {
            return target
        }
        guard let workspace = WorkspaceController.existing?.workspace, workspace.window === window,
              let composer = workspace.selectedPane?.composer
        else { return nil }
        return composer
    }
}

/// Settings › Speech › Hold to talk: which key, and whether it works in other apps.
struct DictationHoldKeySettings: View {
    @ObservedObject private var prefs = DictationHoldKeyPreferences.shared
    @ObservedObject private var monitor = DictationHoldKeyMonitor.shared
    @ObservedObject private var quickKeys = QuickKeysStore.shared

    var body: some View {
        Picker(selection: $prefs.holdKey) {
            ForEach(DictationHoldKey.allCases) { key in
                Text(key.label(trigger: quickKeys.trigger)).tag(key)
            }
        } label: {
            SettingLabel("Hold to talk", detail: keyDetail)
        }
        .settingsAnchor("speech.holdKey")
        Toggle(isOn: $prefs.everywhere) {
            SettingLabel("Use it in any app", detail: everywhereDetail)
        }
        .disabled(!prefs.holdKey.worksEverywhere)
        .onChange(of: prefs.everywhere) { _, on in
            if on { monitor.requestAccess() }
        }
        .settingsAnchor("speech.holdKeyEverywhere")
        if prefs.everywhere, prefs.holdKey.worksEverywhere, !monitor.accessGranted {
            HStack {
                Text("Pcode needs Input Monitoring to hear the key in other apps.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Allow…") { monitor.requestAccess() }
                Button("Open System Settings") { DictationHoldKeyMonitor.openInputMonitoringSettings() }
            }
        } else if prefs.everywhere, prefs.holdKey.worksEverywhere, !monitor.listeningEverywhere {
            Text("Input Monitoring is allowed. Quit and reopen Pcode to finish turning this on.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var keyDetail: String {
        switch prefs.holdKey {
        case .off:
            return "Use the Dictate shortcut or the microphone instead."
        case .quickKeys where quickKeys.trigger == .off:
            return "The Quick Keys key is off in Settings › Keyboard Shortcuts, so there is nothing to hold."
        case .quickKeys:
            return "Tap \(quickKeys.trigger.symbol) for Quick Keys, or hold it by itself to talk into the composer and "
                + "let go to stop. Shortcuts that use \(quickKeys.trigger.symbol) work as usual."
        case .function:
            return "Hold Fn by itself to talk and let go to stop. Set System Settings › Keyboard › "
                + "\"Press 🌐 key to\" to Do Nothing, or macOS reacts to it too."
        default:
            return "Hold \(prefs.holdKey.shortLabel(trigger: quickKeys.trigger)) by itself to talk into the focused composer and let go to stop. "
                + "Chords such as ⌥E still type as usual."
        }
    }

    private var everywhereDetail: String {
        if prefs.holdKey == .quickKeys {
            return "Other apps use the Quick Keys key for their own shortcuts. Pick another key above to talk from any app."
        }
        if monitor.listeningEverywhere {
            return "From another app, holding the key opens a dictation panel that sends to Conductor, a project "
                + "or a session."
        }
        return "Opens a dictation panel from any app. macOS asks you to allow Pcode under Input Monitoring."
    }
}
