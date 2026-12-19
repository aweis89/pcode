import Combine
import Foundation

/// The two primary views of a session (`dev/session-display.md`): Activity is the
/// transcript, watched while the session runs; Results is what came out of it.
enum PCodeSessionViewMode: String, Equatable, Sendable, CaseIterable {
    case activity
    case split
    case results

    var title: String {
        switch self {
        case .activity: return "Activity"
        case .split: return "Split"
        case .results: return "Results"
        }
    }
}

/// Which view a session shows, as a pure reducer over the "Switching" table in
/// `dev/session-display.md`. Defaults do the work, and an explicit choice wins until the
/// next prompt or turn end, except the split layout, which stays until switched.
enum PCodeSessionViewModePolicy {
    struct State: Equatable, Sendable {
        var mode: PCodeSessionViewMode = .activity
        /// The reader picked `mode` by hand; opening the session keeps it.
        var isManual = false
        /// A turn ended while the reader was reading earlier activity: Activity stays, and
        /// the switcher offers "View results".
        var offersResults = false
    }

    enum Event: Equatable, Sendable {
        /// The session was opened (selected). `manual` is the choice saved for it, if any.
        case opened(running: Bool, hasAnswer: Bool, manual: PCodeSessionViewMode?)
        /// The user sent a prompt or a follow-up.
        case promptSubmitted
        /// A model turn began, whoever started it.
        case turnStarted
        /// `followingLive`: the reader had not scrolled up to earlier activity.
        /// `hasAnswer`: the session has an answer to show. `failed`: the turn did not complete.
        case turnEnded(followingLive: Bool, hasAnswer: Bool, failed: Bool)
        case manualSwitch(PCodeSessionViewMode)
        /// Opened from a review notification or PR work item: lands on Results.
        case openedForReview
        /// Opened from a worker question: lands on Activity at that worker.
        case openedForWorkerQuestion
    }

    static func reduce(_ state: State, _ event: Event) -> State {
        var next = state
        switch event {
        case .opened(let running, let hasAnswer, let manual):
            if let manual {
                next.mode = manual
                next.isManual = true
            } else {
                // A running session is watched; an idle one is read. With no finished
                // answer there is nothing to read yet.
                next.mode = (!running && hasAnswer) ? .results : .activity
                next.isManual = false
            }
            next.offersResults = false

        case .promptSubmitted:
            guard state.mode != .split else { break }
            next.mode = .activity
            next.isManual = false
            next.offersResults = false

        case .turnStarted:
            // The reader's own prompt arrives as `.promptSubmitted`. A turn that starts by
            // itself (a continuation, a scheduled prompt) must not pull them out of an
            // answer they are reading, nor undo their choice of Results.
            next.offersResults = false
            if state.mode == .activity { next.isManual = false }

        case .turnEnded(let followingLive, let hasAnswer, let failed):
            // Split already shows both surfaces. Don't replace it under the reader.
            guard state.mode != .split else { break }
            next.isManual = false
            // A failure and its recovery belong in Activity, as does a session with nothing to read.
            guard hasAnswer, !failed else {
                next.offersResults = false
                break
            }
            if state.mode == .results || followingLive {
                next.mode = .results
                next.offersResults = false
            } else {
                // Never steal the reader's position: stay, and offer the way over.
                next.offersResults = true
            }

        case .manualSwitch(let mode):
            next.mode = mode
            next.isManual = true
            next.offersResults = false

        case .openedForReview:
            next.mode = .results
            next.isManual = false
            next.offersResults = false

        case .openedForWorkerQuestion:
            next.mode = .activity
            next.isManual = false
            next.offersResults = false
        }
        return next
    }
}

/// Manual view choices by session ID, so one outlives a relaunch. Only sessions switched by
/// hand are recorded. Split persists across turns; the newest `limit` are kept.
struct PCodeSessionViewModeStore {
    static let defaultsKey = "PCodeSessionViewModeChoices"
    static let limit = 200

    var defaults: UserDefaults = .standard

    private var entries: [[String]] {
        (defaults.array(forKey: Self.defaultsKey) as? [[String]] ?? []).filter { $0.count == 2 }
    }

    func choice(for sessionID: String) -> PCodeSessionViewMode? {
        entries.last(where: { $0[0] == sessionID }).flatMap { PCodeSessionViewMode(rawValue: $0[1]) }
    }

    func set(_ mode: PCodeSessionViewMode?, for sessionID: String) {
        guard !sessionID.isEmpty else { return }
        let current = entries
        if mode == nil, !current.contains(where: { $0[0] == sessionID }) { return }
        var next = current.filter { $0[0] != sessionID }
        if let mode { next.append([sessionID, mode.rawValue]) }
        if next.count > Self.limit { next.removeFirst(next.count - Self.limit) }
        if next.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(next, forKey: Self.defaultsKey)
        }
    }
}

/// One pane's view mode, owned by `PCodeSessionPane`. Views and the transcript observe
/// `mode`; the pane feeds it session events and it applies `PCodeSessionViewModePolicy`.
final class PCodeSessionViewModeState: ObservableObject {
    @Published private(set) var mode: PCodeSessionViewMode = .activity
    @Published private(set) var offersResults = false
    private(set) var isManual = false
    /// The session was opened before its history loaded: the default is applied again once
    /// there is an answer to show, unless something else decided the mode meanwhile.
    private(set) var awaitsHistory = false
    private var hasOpened = false
    /// `mode` is still the default for an idle session, picked when it was opened: a turn
    /// found to be running after all (`attachedMidTurn`) replaces it.
    private var holdsIdleDefault = false
    private let store: PCodeSessionViewModeStore

    init(store: PCodeSessionViewModeStore = PCodeSessionViewModeStore()) {
        self.store = store
    }

    private var state: PCodeSessionViewModePolicy.State {
        .init(mode: mode, isManual: isManual, offersResults: offersResults)
    }

    private func apply(_ event: PCodeSessionViewModePolicy.Event) {
        let next = PCodeSessionViewModePolicy.reduce(state, event)
        isManual = next.isManual
        if next.mode != mode { mode = next.mode }
        if next.offersResults != offersResults { offersResults = next.offersResults }
        holdsIdleDefault = false
    }

    /// The session was selected. `sessionID` is nil before the host reports one.
    func opened(sessionID: String?, running: Bool, hasAnswer: Bool) {
        hasOpened = true
        let manual = sessionID.flatMap { store.choice(for: $0) }
        awaitsHistory = manual == nil && !running && !hasAnswer
        apply(.opened(running: running, hasAnswer: hasAnswer, manual: manual))
        holdsIdleDefault = manual == nil && !running && hasAnswer
    }

    /// The host's history shows a turn still running, in a session that read as idle when
    /// it was opened (the app attached to it after a relaunch): a running session opens on
    /// Activity. Anything the reader did since opening it stands.
    func attachedMidTurn(sessionID: String?) {
        guard holdsIdleDefault else { return }
        opened(sessionID: sessionID, running: true, hasAnswer: true)
    }

    /// For a pane shown without having been selected (the one restored at launch).
    func openIfNeeded(sessionID: String?, running: Bool, hasAnswer: Bool) {
        guard !hasOpened else { return }
        opened(sessionID: sessionID, running: running, hasAnswer: hasAnswer)
    }

    /// History arrived (or changed) for a session opened before it had loaded.
    func historyChanged(sessionID: String?, running: Bool, hasAnswer: Bool) {
        guard awaitsHistory, hasAnswer else { return }
        opened(sessionID: sessionID, running: running, hasAnswer: hasAnswer)
    }

    func promptSubmitted(sessionID: String?) {
        awaitsHistory = false
        if mode != .split { forget(sessionID) }
        apply(.promptSubmitted)
    }

    func turnStarted(sessionID: String?) {
        awaitsHistory = false
        apply(.turnStarted)
        if !isManual { forget(sessionID) }
    }

    /// Show `mode` because something there was asked for (a search hit in the transcript).
    /// Not the reader's standing choice, so it is not saved.
    func reveal(_ mode: PCodeSessionViewMode) {
        awaitsHistory = false
        hasOpened = true
        holdsIdleDefault = false
        // A transcript or worker reveal is already visible above the Results tray.
        if self.mode == .split && mode == .activity { return }
        guard self.mode != mode else { return }
        self.mode = mode
        if offersResults, mode == .results { offersResults = false }
    }

    /// Opened from a review item or past PR row: always land on Results without saving a manual choice.
    func openForReview() {
        awaitsHistory = false
        hasOpened = true
        apply(.openedForReview)
    }

    /// Opened from a worker question (Results "Needs you" or a notification): land on Activity
    /// without saving a manual choice.
    func openForWorkerQuestion() {
        awaitsHistory = false
        hasOpened = true
        apply(.openedForWorkerQuestion)
    }

    func turnEnded(sessionID: String?, followingLive: Bool, hasAnswer: Bool, failed: Bool) {
        awaitsHistory = false
        if mode != .split { forget(sessionID) }
        apply(.turnEnded(followingLive: followingLive, hasAnswer: hasAnswer, failed: failed))
    }

    /// The reader's own switch (the switcher, "View results", "Show in transcript").
    func select(_ mode: PCodeSessionViewMode, sessionID: String?) {
        awaitsHistory = false
        hasOpened = true
        if let sessionID { store.set(mode, for: sessionID) }
        apply(.manualSwitch(mode))
    }

    private func forget(_ sessionID: String?) {
        // Not only when `isManual`: a choice saved before a relaunch may never have been opened.
        guard let sessionID else { return }
        store.set(nil, for: sessionID)
    }
}
