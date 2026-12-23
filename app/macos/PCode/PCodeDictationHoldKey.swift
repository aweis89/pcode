import AppKit
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI

/// A modifier held by itself to talk (Settings › Speech).
enum PCodeDictationHoldKey: String, CaseIterable, Identifiable {
    /// Either ⌥ key.
    case option
    /// The right one only: the left ⌘ is held for too many shortcuts.
    case rightCommand
    case function
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .option: "Option (⌥)"
        case .rightCommand: "Right Command (⌘)"
        case .function: "Fn / Globe"
        case .off: "Off"
        }
    }

    /// The short name used in sentences ("hold ⌥").
    var shortLabel: String {
        switch self {
        case .option: "⌥"
        case .rightCommand: "Right ⌘"
        case .function: "Fn"
        case .off: ""
        }
    }

    /// The virtual key codes that count (a `flagsChanged` event's `keyCode`).
    nonisolated var keyCodes: Set<UInt16> {
        switch self {
        case .option: [58, 61]
        case .rightCommand: [54]
        case .function: [63]
        case .off: []
        }
    }

    /// The modifier flag set while either side of this key is down.
    nonisolated private var flag: NSEvent.ModifierFlags {
        switch self {
        case .option: .option
        case .rightCommand: .command
        case .function: .function
        case .off: []
        }
    }

    /// The device bit saying which side is down, by key code (`NX_DEVICELALTKEYMASK` and
    /// friends); Fn has none.
    nonisolated private static let sideBits: [UInt16: UInt] = [58: 0x20, 61: 0x40, 55: 0x08, 54: 0x10]

    /// The device bits of both sides of this key.
    nonisolated private var bothSides: UInt {
        switch self {
        case .option: 0x60
        case .rightCommand: 0x18
        case .function, .off: 0
        }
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
/// `threshold` seconds with nothing else pressed, so a quick tap, ⌥E or ⌥-click never
/// starts dictation; releasing after that finishes it. Another key, click or modifier soon
/// after engaging (a slow ⌘C) cancels instead: it was a chord after all.
struct PCodeHoldKeyTracker: Equatable {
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

    /// How long after engaging another input still counts as a chord.
    static let chordGrace: TimeInterval = 0.4

    var key: PCodeDictationHoldKey
    private(set) var pressedAt: TimeInterval?
    /// Which key is down, where either side counts.
    private var pressedCode: UInt16?
    private(set) var spoiled = false
    private(set) var engaged = false
    private(set) var engagedAt: TimeInterval?

    init(key: PCodeDictationHoldKey) {
        self.key = key
    }

    mutating func localInput(_ event: NSEvent, at time: TimeInterval) -> Output {
        // AppKit raises an exception for keyCode on mouse, scroll and system events.
        guard event.type == .flagsChanged else { return otherInput(at: time) }
        return flagsChanged(keyCode: event.keyCode, rawFlags: event.modifierFlags.rawValue, at: time)
    }

    mutating func flagsChanged(keyCode: UInt16, rawFlags: UInt, at time: TimeInterval) -> Output {
        guard key != .off else { return .none }
        // The other ⌥ joining in is a chord too.
        guard key.keyCodes.contains(keyCode), pressedCode == nil || pressedCode == keyCode else {
            return otherInput(at: time)
        }
        if key.isPress(keyCode: keyCode, rawFlags: rawFlags) {
            guard pressedAt == nil else { return .none }
            pressedAt = time
            pressedCode = keyCode
            engaged = false
            spoiled = key.othersHeld(with: keyCode, in: rawFlags)
            return spoiled ? .none : .arm
        }
        let wasEngaged = engaged
        reset()
        return wasEngaged ? .release : .none
    }

    /// Any other key, modifier or click while ours is down: a chord such as ⌥E. Once talking
    /// it only counts within `chordGrace` of engaging, so typing while dictating is fine.
    mutating func otherInput(at time: TimeInterval) -> Output {
        guard pressedAt != nil else { return .none }
        guard engaged else {
            spoiled = true
            return .none
        }
        guard let engagedAt, time - engagedAt < Self.chordGrace else { return .none }
        engaged = false
        spoiled = true
        self.engagedAt = nil
        return .cancel
    }

    mutating func tick(at time: TimeInterval, threshold: TimeInterval) -> Output {
        guard let pressedAt, !spoiled, !engaged, time - pressedAt >= threshold - 0.001 else { return .none }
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
final class PCodeDictationHoldKeyPreferences: ObservableObject {
    static let shared = PCodeDictationHoldKeyPreferences()

    enum Key {
        static let holdKey = "PCodeSpeechHoldKey"
        static let everywhere = "PCodeSpeechHoldKeyEverywhere"
    }

    private let defaults: UserDefaults

    @Published var holdKey: PCodeDictationHoldKey { didSet { defaults.set(holdKey.rawValue, forKey: Key.holdKey) } }
    /// Also listen while another app is in front (needs Input Monitoring).
    @Published var everywhere: Bool { didSet { defaults.set(everywhere, forKey: Key.everywhere) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        holdKey = defaults.string(forKey: Key.holdKey).flatMap(PCodeDictationHoldKey.init(rawValue:)) ?? .option
        everywhere = defaults.object(forKey: Key.everywhere) as? Bool ?? false
    }
}

/// Watches the hold key. While Pcode is in front a local monitor needs no permission;
/// with "Use in any app" on, a listen-only event tap (Input Monitoring) covers the time
/// another app is in front and opens the dictation panel (`PCodeDictationPanel`).
@MainActor
final class PCodeDictationHoldKeyMonitor: ObservableObject {
    static let shared = PCodeDictationHoldKeyMonitor()

    /// How long the key must be held alone before it counts.
    static let threshold: TimeInterval = 0.25

    /// Whether macOS lets Pcode listen to keys in other apps.
    @Published private(set) var accessGranted = CGPreflightListenEventAccess()
    /// Whether the system-wide tap is installed and listening.
    @Published private(set) var listeningEverywhere = false

    private let prefs = PCodeDictationHoldKeyPreferences.shared
    private var tracker = PCodeHoldKeyTracker(key: .off)
    private var localMonitor: Any?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    /// The running dictation began with the hold key, so letting go finishes it.
    private var startedByHold = false

    func start() {
        guard !started, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        started = true
        prefs.$holdKey.combineLatest(prefs.$everywhere)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.apply() }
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
        tracker.reset()
        if startedByHold {
            startedByHold = false
            PCodeDictation.shared.finish()
        }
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
        if tracker.key != key { tracker = PCodeHoldKeyTracker(key: key) }
        accessGranted = CGPreflightListenEventAccess()
        if key == .off {
            removeLocalMonitor()
        } else if localMonitor == nil {
            let events: NSEvent.EventTypeMask = [
                .flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .systemDefined,
            ]
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { event in
                MainActor.assumeIsolated {
                    // The tap handles events while another app (or the panel) is in front.
                    guard NSApp.isActive else { return }
                    let monitor = PCodeDictationHoldKeyMonitor.shared
                    let output = monitor.tracker.localInput(event, at: ProcessInfo.processInfo.systemUptime)
                    monitor.handle(output, global: false)
                }
                return event
            }
        }
        if key != .off, prefs.everywhere, accessGranted {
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
                MainActor.assumeIsolated { PCodeDictationHoldKeyMonitor.shared.tapEvent(type, event) }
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
            let now = ProcessInfo.processInfo.systemUptime
            let output = type == .flagsChanged
                ? tracker.flagsChanged(
                    keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                    rawFlags: UInt(event.flags.rawValue), at: now)
                : tracker.otherInput(at: now)
            handle(output, global: true)
        }
    }

    private func handle(_ output: PCodeHoldKeyTracker.Output, global: Bool) {
        switch output {
        case .arm:
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.threshold) { [weak self] in
                guard let self else { return }
                // A release can go unseen (Pcode lost the keyboard, a stalled main thread):
                // only engage if the key really is still down.
                let flags = UInt(CGEventSource.flagsState(.combinedSessionState).rawValue)
                guard self.tracker.key.isDown(in: flags) else {
                    self.tracker.reset()
                    return
                }
                if self.tracker.tick(at: ProcessInfo.processInfo.systemUptime, threshold: Self.threshold) == .engage {
                    self.engage(global: global)
                }
            }
        case .release:
            guard startedByHold else { return }
            startedByHold = false
            PCodeDictation.shared.finish()
        case .cancel:
            guard startedByHold else { return }
            startedByHold = false
            PCodeDictation.shared.cancel()
        case .none, .engage:
            break
        }
    }

    private func engage(global: Bool) {
        let dictation = PCodeDictation.shared
        guard PCodeSpeechPreferences.shared.enabled, PCodeDictation.isSupported, dictation.phase == .idle else { return }
        if !global, Self.workerSelected(
            responder: NSApp.keyWindow?.firstResponder,
            pane: PCodeWorkspaceController.existing?.workspace.selectedPane) { return }
        // The microphone prompt would outlast the hold: ask now, dictate on the next hold.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        }
        startedByHold = true
        if !global, let composer = Self.focusedComposer() {
            dictation.start(composer)
        } else {
            PCodeDictationPanel.shared.present(dictate: true)
        }
    }

    /// A worker editor (possibly Alongside) must never fall through to Main's saved draft.
    static func workerSelected(responder: NSResponder?, pane: PCodeSessionPane?) -> Bool {
        if let editor = responder as? PCodeComposerTextView { return editor.dictationTarget == nil }
        return pane?.activeAgentsUI.selectedAgentID != nil
    }

    /// The composer that has the keyboard, else the selected session's in the front window.
    static func focusedComposer() -> (any PCodeDictationTarget)? {
        guard let window = NSApp.keyWindow else { return nil }
        if let editor = window.firstResponder as? PCodeComposerTextView, let target = editor.dictationTarget {
            return target
        }
        guard let workspace = PCodeWorkspaceController.existing?.workspace, workspace.window === window,
              let composer = workspace.selectedPane?.composer
        else { return nil }
        return composer
    }
}

/// Settings › Speech › Hold to talk: which key, and whether it works in other apps.
struct PCodeDictationHoldKeySettings: View {
    @ObservedObject private var prefs = PCodeDictationHoldKeyPreferences.shared
    @ObservedObject private var monitor = PCodeDictationHoldKeyMonitor.shared

    var body: some View {
        Picker(selection: $prefs.holdKey) {
            ForEach(PCodeDictationHoldKey.allCases) { key in
                Text(key.label).tag(key)
            }
        } label: {
            PCodeSettingLabel("Hold to talk", detail: keyDetail)
        }
        .settingsAnchor("speech.holdKey")
        Toggle(isOn: $prefs.everywhere) {
            PCodeSettingLabel("Use it in any app", detail: everywhereDetail)
        }
        .disabled(prefs.holdKey == .off)
        .onChange(of: prefs.everywhere) { _, on in
            if on { monitor.requestAccess() }
        }
        .settingsAnchor("speech.holdKeyEverywhere")
        if prefs.everywhere, prefs.holdKey != .off, !monitor.accessGranted {
            HStack {
                Text("Pcode needs Input Monitoring to hear the key in other apps.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Allow…") { monitor.requestAccess() }
                Button("Open System Settings") { PCodeDictationHoldKeyMonitor.openInputMonitoringSettings() }
            }
        } else if prefs.everywhere, prefs.holdKey != .off, !monitor.listeningEverywhere {
            Text("Input Monitoring is allowed. Quit and reopen Pcode to finish turning this on.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var keyDetail: String {
        switch prefs.holdKey {
        case .off:
            return "Use the Dictate shortcut or the microphone instead."
        case .function:
            return "Hold Fn by itself to talk and let go to stop. Set System Settings › Keyboard › "
                + "\"Press 🌐 key to\" to Do Nothing, or macOS reacts to it too."
        default:
            return "Hold \(prefs.holdKey.shortLabel) by itself to talk into the focused composer and let go to stop. "
                + "Chords such as ⌥E still type as usual."
        }
    }

    private var everywhereDetail: String {
        if monitor.listeningEverywhere {
            return "From another app, holding the key opens a dictation panel that sends to Conductor, a project "
                + "or a session."
        }
        return "Opens a dictation panel from any app. macOS asks you to allow Pcode under Input Monitoring."
    }
}
