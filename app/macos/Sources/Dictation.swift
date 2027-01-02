import AppKit
import AVFoundation
import Combine
import Speech

/// Native dictation into a composer. One recording at a time, app-wide.
///
/// A dictation is one editing transaction on the composer's text view, not a stream of
/// keystrokes: live text replaces the selection with undo registration off (the volatile
/// tail drawn muted), and when it lands the draft goes back to how it was and the final text
/// goes in as a single `insertText`, so ⌘Z removes the whole dictation and Esc restores the
/// draft and selection exactly.
///
/// | Key while dictating | Does |
/// | --- | --- |
/// | Dictate shortcut | finish (a long press finishes on release) |
/// | Return | finish |
/// | ⌘Return | finish and send |
/// | Esc | cancel, restoring the draft |
///
/// The target is usually a composer; the global dictation panel (`DictationPanel`) is
/// the other one.
@MainActor
protocol DictationTarget: AnyObject {
    /// The text view dictation types into, once mounted.
    var dictationTextView: NSTextView? { get }
    /// True while dictation itself edits the text, so the target's edit hook can tell a
    /// dictation edit from the user's (which ends the dictation: `draftEdited`).
    var settingText: Bool { get set }
    /// Give the text view the keyboard.
    func focus()
    func dictationToast(_ text: String, seconds: TimeInterval)
    /// Send what is in the text view (⌘Return).
    func submitCurrentDraft()
    /// The commands that can be spoken here ("slash compact"); nil where there are none.
    var spokenCommands: CommandCatalog? { get }
}

extension DictationTarget {
    var spokenCommands: CommandCatalog? { nil }
}

extension ComposerSession: DictationTarget {
    var dictationTextView: NSTextView? { textView }
    func dictationToast(_ text: String, seconds: TimeInterval) { showToast(text, seconds: seconds) }
    var spokenCommands: CommandCatalog? { completion.catalog }
}

@MainActor
final class Dictation: ObservableObject {
    static let shared = Dictation(log: .shared)

    enum Phase: Equatable {
        case idle
        /// Opening the microphone, or downloading the language model.
        case preparing
        /// The microphone is on. The model may still be loading; what is said waits for it.
        case listening
        /// Waiting for the recogniser's last words.
        case finishing
        /// The cleanup model is running.
        case polishing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var startedAt: Date?
    /// The composer being dictated into.
    @Published private(set) var targetID: ObjectIdentifier?
    let meter = DictationMeter()

    /// A press longer than this counts as hold-to-talk: releasing it finishes.
    static let holdThreshold: TimeInterval = 0.35

    /// macOS 26's on-device recogniser runs on this Mac (asked once; it can't change at runtime).
    private nonisolated static let hasOnDeviceSpeech: Bool = {
        if #available(macOS 26.0, *) { return SpeechEngine.isAvailable }
        return false
    }()

    /// The microphone code needs macOS 26, whoever transcribes.
    nonisolated static var canRecord: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// Dictation works here with the chosen provider.
    nonisolated static var isSupported: Bool {
        switch SpeechPreferences.shared.provider {
        case .apple: hasOnDeviceSpeech
        case .assemblyAI: canRecord
        }
    }

    private weak var session: (any DictationTarget)?
    private var transaction: DictationTransaction?
    private var engine: (any SpeechTranscribing)?
    /// Where dictations are kept when the user asked for that.
    private let log: DictationLog?
    private var recording: DictationRecording?
    private let makeEngine: @MainActor (SpeechEvents) -> (any SpeechTranscribing)?
    private var startTask: Task<Void, Never>?
    private var generation = 0
    private var holdMonitor: Any?
    /// What the recogniser has shown so far, finalized plus volatile: the fallback when its
    /// final answer fails, comes back empty or takes too long.
    private var heard = ""
    /// A correction the user just made to dictated text, offered for remembering (the chip).
    struct Suggestion: Equatable {
        let offer: DictationWatch.Offer
        let sessionID: ObjectIdentifier
    }

    @Published private(set) var suggestion: Suggestion?

    /// The offer to show in `session`'s composer, if it is the one being watched.
    func suggestion(for session: ComposerSession) -> Suggestion? {
        watchSession === session ? suggestion : nil
    }
    /// Follows the draft after a dictation lands, looking for the user fixing a word in it.
    private var watch: DictationWatch?
    private weak var watchSession: ComposerSession?
    private var pendingOffer: DispatchWorkItem?
    private var suggestionExpiry: DispatchWorkItem?
    /// The edit must rest this long before it is offered, so a half-typed word never is.
    static var offerDelay: TimeInterval = 0.9
    static let suggestionLifetime: TimeInterval = 15
    /// The least to wait for the last words (`SpeechTranscribing.finishDeadline`) while the
    /// model is still loading: a short dictation can be over before it is.
    static let startingFinishDeadline: TimeInterval = 10
    /// The engine hasn't finished starting.
    private var starting = false

    init(log: DictationLog? = nil, makeEngine: @escaping @MainActor (SpeechEvents) -> (any SpeechTranscribing)? = { events in
        guard #available(macOS 26.0, *) else { return nil }
        switch SpeechPreferences.shared.provider {
        case .apple: return SpeechEngine(events: events)
        case .assemblyAI:
            return SpeechPreferences.shared.assemblyAI.map { AssemblyAIEngine(events: events, settings: $0) }
        }
    }) {
        self.log = log
        self.makeEngine = makeEngine
    }

    func isActive(for session: any DictationTarget) -> Bool {
        phase != .idle && targetID == ObjectIdentifier(session)
    }

    // MARK: Control

    /// The shortcut, menu and microphone button: start, or finish the running dictation.
    func toggle(_ session: any DictationTarget) {
        // A held shortcut repeats; only the first press counts.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if isActive(for: session) {
            finish()
        } else if phase != .idle {
            // Another composer is dictating: land that one first.
            finish()
        } else {
            start(session)
        }
    }

    func start(_ session: any DictationTarget) {
        guard phase == .idle else { return }
        guard Self.isSupported else {
            session.dictationToast("Dictation needs macOS 26 or later.", seconds: 3)
            return
        }
        guard SpeechPreferences.shared.enabled else {
            session.dictationToast("Dictation is off in Settings › Speech.", seconds: 3)
            return
        }
        if SpeechPreferences.shared.provider == .assemblyAI, SpeechPreferences.shared.assemblyAI == nil {
            session.dictationToast("Add your AssemblyAI API key in Settings › Speech.", seconds: 5)
            return
        }
        let pressed = Self.shortcutPress()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { self.start(session) } else { Self.explainMicrophoneAccess(session) }
                }
            }
            return
        default:
            Self.explainMicrophoneAccess(session)
            return
        }
        begin(session, pressed: pressed)
    }

    /// Start listening, with permission and settings already checked.
    func begin(_ session: any DictationTarget, pressed: UInt16? = nil) {
        guard phase == .idle else { return }
        session.focus()
        // The pane may not have mounted its editor yet.
        guard let textView = session.dictationTextView else { return }

        stopWatching()
        generation += 1
        let generation = generation
        self.session = session
        targetID = ObjectIdentifier(session)
        transaction = DictationTransaction(textView: textView, session: session, meter: meter)
        meter.reset()
        startedAt = Date()
        phase = .preparing
        heard = ""
        if let pressed { watchForRelease(of: pressed) }

        let meter = meter
        let recording = log?.recording()
        self.recording = recording
        let events = SpeechEvents(
            listening: { [weak self] on in
                guard let self, self.generation == generation else { return }
                if on, self.phase == .preparing { self.phase = .listening }
                guard !on else { return }
                if self.phase == .finishing {
                    session.dictationToast("Downloading the speech model. Try again in a minute.", seconds: 5)
                    self.cancel()
                } else {
                    session.dictationToast(
                        "Downloading the speech model. Start talking when it says Listening.", seconds: 5)
                    self.phase = .preparing
                }
            },
            text: { [weak self] finalized, volatile in
                guard let self, self.generation == generation, self.phase != .idle else { return }
                self.heard = DictationTransaction.joined(finalized, volatile)
                self.transaction?.show(finalized: finalized, volatile: volatile)
            },
            level: { level in
                DispatchQueue.main.async { meter.push(level) }
            },
            audio: recording.map { recording in { recording.append($0) } },
            interrupted: { [weak self] reason in
                // Land what was heard.
                guard let self, self.generation == generation else { return }
                switch reason {
                case .microphoneChanged:  // a headset plugged in
                    session.dictationToast("The microphone changed, so dictation stopped.", seconds: 3)
                case .tooLong:
                    session.dictationToast("Dictation stopped at the longest length set in Settings › Speech.", seconds: 5)
                case .unreachable:
                    session.dictationToast("Dictation stopped: the connection isn't working.", seconds: 5)
                }
                self.finish()
            })
        guard let engine = makeEngine(events) else { return end(restoring: true) }
        self.engine = engine
        starting = true
        startTask = Task { [weak self] in
            do {
                try await engine.start()
                guard let self, self.generation == generation else { return await engine.cancel() }
                self.starting = false
            } catch {
                // Always release the microphone and analyzer, even after a cancel.
                await engine.cancel()
                guard let self, self.generation == generation else { return }
                self.end(restoring: true)
                session.dictationToast("Dictation failed: \(error.localizedDescription)", seconds: 5)
            }
        }
    }

    /// Stop listening and put the text in the draft; `send` then submits it.
    func finish(send: Bool = false) {
        stopWatchingForRelease()
        switch phase {
        case .idle, .finishing, .polishing:
            return
        case .preparing:
            // Nothing could have been heard yet.
            cancel()
            return
        case .listening:
            break
        }
        guard let engine else { return cancel() }
        phase = .finishing
        meter.reset()
        let deadline = max(engine.finishDeadline, starting ? Self.startingFinishDeadline : 0)
        let generation = generation
        let session = session
        let startedAt = startedAt ?? Date()
        Task { [weak self] in
            let final: Result<String, Error>? = await Deadline.run(seconds: deadline) {
                do { return .success(try await engine.finish()) } catch { return .failure(error) }
            }
            if final == nil { await engine.cancel() }
            guard let self, self.generation == generation else { return }
            var raw = ""
            var problem: String?
            switch final {
            case .success(let text): raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .failure(let error): problem = error.localizedDescription
            case nil: if engine.writesFinishedText { problem = "The transcription took too long." }
            }
            let isFinished = engine.writesFinishedText && !raw.isEmpty
            // An empty or late answer never discards words the user watched appear.
            if raw.isEmpty { raw = self.heard.trimmingCharacters(in: .whitespacesAndNewlines) }
            if engine.writesFinishedText, !isFinished, !raw.isEmpty, problem == nil {
                problem = "No finished text came back."
            }
            let heard = raw
            let prefs = SpeechPreferences.shared
            // Fixes the user taught that never need context ("Shezmoi" → "chezmoi").
            raw = SpeechCorrections.apply(raw, prefs.corrections)
            var swaps: [String: String] = [:]
            if prefs.cleanup, !isFinished {
                let matched = SpeechNames.apply(
                    raw, names: prefs.listedNames(), unknown: SpeechPreferences.unknownWords(in: raw))
                (raw, swaps) = (matched.text, matched.heard)
            }
            self.transaction?.show(finalized: raw, volatile: "")
            var text = raw
            var suggested: String?
            if !raw.isEmpty, prefs.cleanup, !isFinished, SpeechCleanup.isAvailable {
                self.phase = .polishing
                let terms = prefs.terms()
                // Only made-up words may replace sound-alikes; ordinary ones just get their capitals.
                let names = prefs.soundAlikeNames()
                if let cleaned = await SpeechCleanup.clean(
                    raw, terms: terms, names: names, listed: prefs.listedNames(),
                    unknown: SpeechPreferences.unknownWords(in: raw),
                    corrections: prefs.corrections) {
                    text = cleaned.kept
                    suggested = cleaned.suggested
                }
                guard self.generation == generation else { return }
            }
            var command: String?
            if let catalog = session?.spokenCommands, self.transaction?.isWholeDraft == true {
                // The words as heard are the fallback, should cleanup have reworded the command.
                command = SpeechCommand.commandLine(in: text, catalog: catalog)
                    ?? SpeechCommand.commandLine(in: raw, catalog: catalog)
                    ?? SpeechCommand.commandLine(in: heard, catalog: catalog)
            }
            let landed = self.transaction?.commit(text, as: command) ?? false
            let body = self.transaction?.landedBody
            let recording = self.recording
            self.end(restoring: false)
            if landed, !text.isEmpty, let recording, let session {
                self.log?.landed(
                    DictationLog.Entry(
                        id: DictationLog.newID(at: startedAt), at: startedAt, heard: heard, corrected: raw,
                        suggested: suggested, kept: text, command: command),
                    recording: recording, in: session)
            }
            // Corrections are learned in composers; the panel's text is sent straight away.
            if landed, !send, command == nil, let body, let composer = session as? ComposerSession {
                self.watchForCorrections(in: composer, dictated: body, swaps: swaps)
            }
            if let problem {
                // A draft that was never finished is for the user to check, not to send.
                session?.dictationToast(
                    text.isEmpty ? "Dictation failed: \(problem)" : "\(problem) This is the live text, so check it.",
                    seconds: 6)
            } else if text.isEmpty {
                session?.dictationToast("Didn't catch anything.", seconds: 3)
            } else if send, landed {
                session?.submitCurrentDraft()
            }
        }
    }

    /// Cancel only if `session` is the one dictating (its pane is closing).
    func cancel(for session: any DictationTarget) {
        if isActive(for: session) { cancel() }
    }

    /// Stop and put the draft back as it was.
    func cancel() {
        guard phase != .idle else { return }
        if let engine { Task { await engine.cancel() } }
        end(restoring: true)
    }

    private func end(restoring: Bool) {
        generation += 1
        stopWatchingForRelease()
        startTask?.cancel()
        startTask = nil
        if restoring { transaction?.restore() }
        transaction?.close()
        transaction = nil
        engine = nil
        recording = nil
        starting = false
        heard = ""
        phase = .idle
        startedAt = nil
        targetID = nil
        session = nil
        meter.reset()
    }

    // MARK: Keys

    /// The composer's keys while it is dictating, and the Dictate shortcut. True when taken.
    func handleKey(_ event: NSEvent, in session: any DictationTarget, keyEquivalent: Bool) -> Bool {
        let isShortcut = ShortcutStore.shared.matches(.dictate, event)
        guard isActive(for: session) else {
            guard isShortcut else { return false }
            toggle(session)
            return true
        }
        if isShortcut {
            if !event.isARepeat { finish() }
            return true
        }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        switch event.keyCode {
        case 53:
            cancel()
            return true
        case 36, 76:
            finish(send: mods == .command)
            return true
        default:
            // Typing waits until the text lands, and so do chords that edit the draft (undo,
            // paste, cut, Insert File): the draft is mid-transaction with undo off. Other ⌘
            // chords (⌘W, ⌘K) keep working.
            return !keyEquivalent || Self.editsDraft(event)
        }
    }

    /// ⌘Z, ⇧⌘Z, ⌘V (with any extra modifiers), ⌘X and the Insert File shortcut.
    static func editsDraft(_ event: NSEvent) -> Bool {
        if ShortcutStore.shared.matches(.insertFile, event) { return true }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard mods.contains(.command), let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        return ["z", "v", "x"].contains(key)
    }

    // MARK: Learning from corrections

    /// Every change to a composer's draft. While dictating, an edit dictation didn't make
    /// ends it; afterwards, a fix to the dictated text may become an offer to remember it.
    func draftChanged(in session: ComposerSession, text: String, programmatic: Bool) {
        if text.isEmpty { DictationLog.shared.draftEmptied(session) }
        if isActive(for: session) {
            if !programmatic { draftEdited(in: session) }
            return
        }
        guard watch != nil, watchSession === session else { return }
        // A send, a history recall or a draft move: the dictated text is gone.
        if programmatic || text.isEmpty { return stopWatching() }
        guard let textView = session.textView else { return }
        // An input method is still composing: wait for the finished word.
        if textView.hasMarkedText() { return }
        // Undo and redo put old text back; that is not the user teaching a spelling.
        if let undo = textView.undoManager, undo.isUndoing || undo.isRedoing {
            pendingOffer?.cancel()
            pendingOffer = nil
            clearSuggestion()
            watch?.rebase(to: text)
            return
        }
        let offer = watch?.update(text)
        // Typing somewhere else leaves a fix just made on offer; reworking the same words
        // replaces or withdraws it.
        if offer == nil, watch?.movedOn == true { return }
        pendingOffer?.cancel()
        pendingOffer = nil
        if let suggestion, suggestion.offer != offer { clearSuggestion() }
        guard let offer, suggestion == nil, Self.isNew(offer) else { return }
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, self.watchSession === session else { return }
            self.suggestion = Suggestion(offer: offer, sessionID: ObjectIdentifier(session))
            let expiry = DispatchWorkItem { [weak self] in self?.dismissSuggestion() }
            self.suggestionExpiry = expiry
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.suggestionLifetime, execute: expiry)
        }
        pendingOffer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.offerDelay, execute: work)
    }

    /// A dictation just landed at `dictated` in `session`'s draft: watch it for fixes.
    func watchForCorrections(in session: ComposerSession, dictated: NSRange, swaps: [String: String] = [:]) {
        stopWatching()
        guard let draft = session.textView?.string else { return }
        watch = DictationWatch(baseline: draft, dictated: dictated, swaps: swaps)
        watchSession = session
    }

    /// The chip's Remember: save the fix for every later dictation.
    func acceptSuggestion() {
        guard let suggestion else { return }
        let prefs = SpeechPreferences.shared
        switch suggestion.offer {
        case .pair(let heard, let meant):
            let contextual = prefs.learn(heard: heard, meant: meant)
            watchSession?.showToast(contextual
                ? "Will write “\(meant)” for “\(heard)” when it fits."
                : "Will write “\(meant)” for “\(heard)”.")
        case .term(let term):
            prefs.setTerm(term)
            watchSession?.showToast("Will spell it “\(term)”.")
        }
        dismissSuggestion()
    }

    /// Drop the offer; the draft as it stands is the new starting point.
    func dismissSuggestion() {
        clearSuggestion()
        if let draft = watchSession?.textView?.string { watch?.rebase(to: draft) }
    }

    private func clearSuggestion() {
        suggestionExpiry?.cancel()
        suggestionExpiry = nil
        if suggestion != nil { suggestion = nil }
    }

    private func stopWatching() {
        pendingOffer?.cancel()
        pendingOffer = nil
        clearSuggestion()
        watch = nil
        watchSession = nil
    }

    /// Whether `offer` would teach something not already saved.
    static func isNew(_ offer: DictationWatch.Offer) -> Bool {
        let prefs = SpeechPreferences.shared
        switch offer {
        case .pair(let heard, let meant):
            let candidate = SpeechCorrection(heard: heard, meant: meant, contextual: false)
            return !prefs.corrections.contains { $0.heardKey == candidate.heardKey && $0.meantKey == candidate.meantKey }
        case .term(let term):
            return !prefs.terms().contains(term)
        }
    }

    /// The user (or code such as a draft move) changed the draft while dictating: stop
    /// listening and leave their text alone.
    func draftEdited(in session: any DictationTarget) {
        guard isActive(for: session) else { return }
        if let engine { Task { await engine.cancel() } }
        transaction?.abandon()
        end(restoring: false)
    }

    /// The composer left its window (pane closed or switched away): land what was heard.
    func composerLeftWindow(_ session: any DictationTarget) {
        guard isActive(for: session) else { return }
        finish()
    }

    private static func shortcutPress() -> UInt16? {
        guard let event = NSApp.currentEvent, event.type == .keyDown,
              ShortcutStore.shared.matches(.dictate, event)
        else { return nil }
        return event.keyCode
    }

    /// Hold-to-talk: releasing a shortcut held past `holdThreshold` finishes.
    private func watchForRelease(of keyCode: UInt16) {
        stopWatchingForRelease()
        let pressedAt = Date()
        let modifiers = ShortcutStore.shared.shortcut(for: .dictate)?.modifierFlags ?? []
        holdMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .flagsChanged]) { [weak self] event in
            // The key itself, or (in case a ⌘-held keyUp never arrives) letting go of a modifier.
            let released = event.type == .keyUp
                ? event.keyCode == keyCode
                : !event.modifierFlags.intersection([.shift, .control, .option, .command]).isSuperset(of: modifiers)
            guard released else { return event }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopWatchingForRelease()
                if Date().timeIntervalSince(pressedAt) >= Self.holdThreshold { self.finish() }
            }
            return event
        }
    }

    private func stopWatchingForRelease() {
        if let holdMonitor { NSEvent.removeMonitor(holdMonitor) }
        holdMonitor = nil
    }

    private static func explainMicrophoneAccess(_ session: any DictationTarget) {
        session.dictationToast(
            "Dictation needs microphone access: System Settings › Privacy & Security › Microphone.", seconds: 6)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The recent input levels the waveform draws, kept apart from `Dictation` so ~40
/// updates a second redraw only the waveform, not the composer. Levels are envelope-smoothed
/// (fast rise, slow fall) so speech reads as shapes rather than per-buffer jitter.
@MainActor
final class DictationMeter: ObservableObject {
    static let sampleCount = 40
    /// Envelope coefficients per sample: how far toward a louder / quieter input to move.
    nonisolated static let attack: Float = 0.65
    nonisolated static let release: Float = 0.18
    @Published private(set) var levels = Array(repeating: Float(0), count: sampleCount)
    /// When the newest level arrived (`CACurrentMediaTime`), so the waveform can glide between samples.
    private(set) var lastPushAt: CFTimeInterval = 0
    /// Smoothed time between pushes; the waveform scrolls one bar over this long.
    private(set) var interval: CFTimeInterval = 1.0 / 40

    func push(_ level: Float, at now: CFTimeInterval = CACurrentMediaTime()) {
        if lastPushAt > 0 { interval = Self.updatedInterval(interval, measured: now - lastPushAt) }
        lastPushAt = now
        let smoothed = Self.envelope(previous: levels.last ?? 0, input: level)
        levels.removeFirst()
        levels.append(smoothed)
    }

    func reset() {
        lastPushAt = 0
        if levels.contains(where: { $0 != 0 }) { levels = Array(repeating: 0, count: Self.sampleCount) }
    }

    /// One attack/release step from `previous` toward `input`, both 0...1.
    nonisolated static func envelope(
        previous: Float, input: Float,
        attack: Float = DictationMeter.attack, release: Float = DictationMeter.release
    ) -> Float {
        let target = min(1, max(0, input))
        let coefficient = target > previous ? attack : release
        return previous + (target - previous) * coefficient
    }

    /// Eases the push-interval estimate toward a new measurement, ignoring gaps (a paused
    /// engine) and bursts so one odd buffer can't make the scroll lurch.
    nonisolated static func updatedInterval(_ current: CFTimeInterval, measured: CFTimeInterval) -> CFTimeInterval {
        let clamped = min(0.1, max(1.0 / 120, measured))
        return current + (clamped - current) * 0.2
    }
}

/// One dictation's edit to a composer (see `Dictation`).
@MainActor
final class DictationTransaction {
    private weak var textView: NSTextView?
    private weak var session: (any DictationTarget)?
    private weak var undoManager: UndoManager?
    private var undoDisabled = false
    /// What the dictation replaces: the selection when it started.
    private let originalRange: NSRange
    private let originalText: String
    private let typingAttributes: [NSAttributedString.Key: Any]
    /// Where the committed words sit in the draft (without the spaces added around them).
    private(set) var landedBody: NSRange?
    /// Where the live text is now.
    private var liveRange: NSRange
    /// The whole draft as the last update left it; anything else means the user edited it.
    private var expected: String
    /// The caret that marks where the words are going, until the dictation ends.
    private var caret: DictationCaret?

    init(textView: NSTextView, session: any DictationTarget, meter: DictationMeter? = nil) {
        self.textView = textView
        self.session = session
        let range = textView.selectedRange()
        originalRange = range
        originalText = (textView.string as NSString).substring(with: range)
        typingAttributes = textView.typingAttributes
        liveRange = range
        expected = textView.string
        textView.breakUndoCoalescing()
        undoManager = textView.undoManager
        undoManager?.disableUndoRegistration()
        undoDisabled = true
        caret = DictationCaret(textView: textView, meter: meter)
    }

    /// Whether the draft is still as the dictation left it.
    private var intact: Bool { textView?.string == expected }

    /// Replace the live text with `finalized` + `volatile`, tinted, the volatile tail muted.
    func show(finalized: String, volatile: String) {
        guard let textView, intact else { return }
        let parts = Self.spaced(Self.joined(finalized, volatile), in: textView.string as NSString, replacing: liveRange)
        let committedLength = (Self.trimLeading(finalized) as NSString).length
        replace(liveRange, with: parts.text)
        liveRange = NSRange(location: originalRange.location, length: (parts.text as NSString).length)
        let color = textView.textColor ?? .textColor
        textView.textStorage?.addAttribute(.foregroundColor, value: color, range: liveRange)
        clearTint()
        let bodyStart = liveRange.location + parts.prefixLength
        if parts.bodyLength > 0, let tint = caret?.color.withAlphaComponent(0.14) {
            textView.textStorage?.addAttribute(
                .backgroundColor, value: tint, range: NSRange(location: bodyStart, length: parts.bodyLength))
        }
        let volatileStart = bodyStart + min(committedLength, parts.bodyLength)
        let volatileLength = bodyStart + parts.bodyLength - volatileStart
        if volatileLength > 0 {
            textView.textStorage?.addAttribute(
                .foregroundColor, value: color.withAlphaComponent(0.45),
                range: NSRange(location: volatileStart, length: volatileLength))
        }
        textView.typingAttributes = typingAttributes
        let caret = NSRange(location: bodyStart + parts.bodyLength, length: 0)
        textView.setSelectedRange(caret)
        textView.scrollRangeToVisible(caret)
        self.caret?.update()
        expected = textView.string
    }

    private func clearTint() {
        guard let storage = textView?.textStorage else { return }
        storage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: storage.length))
    }

    /// Land `text` as one undoable edit. With `command`, that then replaces the draft as a
    /// second one, so ⌘Z brings the words back when they weren't meant as a command.
    /// False when the user changed the draft meanwhile (their edit wins and the live text
    /// stays as it was).
    @discardableResult
    func commit(_ text: String, as command: String? = nil) -> Bool {
        guard let textView, intact else { return false }
        clearTint()
        replace(liveRange, with: originalText)
        enableUndo()
        guard !text.isEmpty else {
            textView.setSelectedRange(originalRange)
            return true
        }
        let parts = Self.spaced(text, in: textView.string as NSString, replacing: originalRange)
        textView.typingAttributes = typingAttributes
        session?.settingText = true
        undoStep { textView.insertText(parts.text, replacementRange: originalRange) }
        session?.settingText = false
        textView.breakUndoCoalescing()
        let inserted = NSRange(location: originalRange.location, length: (parts.text as NSString).length)
        textView.textStorage?.addAttribute(.foregroundColor, value: textView.textColor ?? .textColor, range: inserted)
        textView.setSelectedRange(NSRange(location: originalRange.location + parts.prefixLength + parts.bodyLength, length: 0))
        guard let command else {
            landedBody = NSRange(location: originalRange.location + parts.prefixLength, length: parts.bodyLength)
            return true
        }
        let draft = NSRange(location: 0, length: (textView.string as NSString).length)
        session?.settingText = true
        undoStep { textView.insertText(command, replacementRange: draft) }
        session?.settingText = false
        textView.breakUndoCoalescing()
        return true
    }

    /// Whether there is no other text around the dictation.
    var isWholeDraft: Bool {
        guard let textView, NSMaxRange(liveRange) <= (textView.string as NSString).length else { return false }
        return (textView.string as NSString).replacingCharacters(in: liveRange, with: "").allSatisfy(\.isWhitespace)
    }

    /// Runs `edit` as an undo step of its own. Undo otherwise groups by event, which would
    /// join edits made back to back; inside a group already open there is no splitting them.
    private func undoStep(_ edit: () -> Void) {
        guard let undoManager, undoManager.groupsByEvent, undoManager.groupingLevel == 0 else { return edit() }
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        edit()
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = true
    }

    /// Someone else edited the draft: keep the text as it is, undim any volatile words, and
    /// drop the undo history, whose ranges no longer match the text (the live edits were
    /// never registered). The undo manager is the window's, so this clears it window-wide;
    /// that only happens on this rare path.
    func abandon() {
        guard let textView else { return }
        let length = (textView.string as NSString).length
        if length > 0 {
            textView.textStorage?.addAttribute(
                .foregroundColor, value: textView.textColor ?? .textColor, range: NSRange(location: 0, length: length))
        }
        clearTint()
        textView.typingAttributes = typingAttributes
        enableUndo()
        undoManager?.removeAllActions()
    }

    /// Finalized text and the volatile tail, with a space between if neither brings one.
    nonisolated static func joined(_ finalized: String, _ volatile: String) -> String {
        guard let last = finalized.last, let first = volatile.first,
              !last.isWhitespace, !first.isWhitespace,
              !",.;:!?".contains(first)
        else { return finalized + volatile }
        return finalized + " " + volatile
    }

    /// Put the draft and selection back as they were.
    func restore() {
        guard let textView, intact else { return }
        clearTint()
        replace(liveRange, with: originalText)
        let color = textView.textColor ?? .textColor
        textView.textStorage?.addAttribute(
            .foregroundColor, value: color, range: NSRange(location: originalRange.location, length: originalRange.length))
        textView.typingAttributes = typingAttributes
        textView.setSelectedRange(originalRange)
        liveRange = originalRange
    }

    func close() {
        caret?.remove()
        caret = nil
        enableUndo()
    }

    private func enableUndo() {
        guard undoDisabled else { return }
        undoDisabled = false
        undoManager?.enableUndoRegistration()
    }

    private func replace(_ range: NSRange, with text: String) {
        guard let textView, NSMaxRange(range) <= (textView.string as NSString).length else { return }
        session?.settingText = true
        if textView.shouldChangeText(in: range, replacementString: text) {
            textView.textStorage?.replaceCharacters(in: range, with: text)
            textView.didChangeText()
        }
        session?.settingText = false
        expected = textView.string
    }

    nonisolated struct Spaced: Equatable {
        let text: String
        let prefixLength: Int
        let bodyLength: Int
    }

    /// `body` with a space before and after where it would otherwise touch the text around
    /// `range` (the span it replaces in `draft`).
    nonisolated static func spaced(_ body: String, in draft: NSString, replacing range: NSRange) -> Spaced {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Spaced(text: "", prefixLength: 0, bodyLength: 0) }
        func touches(_ index: Int) -> Bool {
            guard index >= 0, index < draft.length,
                  let scalar = UnicodeScalar(draft.character(at: index))
            else { return false }
            return !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
        let prefix = touches(range.location - 1) ? " " : ""
        let suffix = touches(NSMaxRange(range)) ? " " : ""
        return Spaced(
            text: prefix + trimmed + suffix,
            prefixLength: (prefix as NSString).length,
            bodyLength: (trimmed as NSString).length)
    }

    nonisolated static func trimLeading(_ text: String) -> String {
        String(text.drop(while: \.isWhitespace))
    }
}
