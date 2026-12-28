import Combine
import SwiftUI

/// The first turn of a fork sent off with a prompt, followed from the session it was forked from.
///
/// `/fork PROMPT` leaves the user where they are, so the line above that session's editor says
/// how the fork is doing. It stays until the turn has ended and the user has switched away:
/// before that there is something to wait for, or an ending nobody has seen yet.
final class BackgroundFork: ObservableObject {
    enum Phase: Equatable {
        /// Starting up counts: the prompt is on its way.
        case running
        case waiting
        case finished
        case failed
        case stopped

        var hasEnded: Bool { self == .finished || self == .failed || self == .stopped }

        var text: String {
            switch self {
            case .running: return "Your prompt is running in a new fork."
            case .waiting: return "The fork needs you."
            case .finished: return "The fork finished."
            case .failed: return "The fork’s turn failed."
            case .stopped: return "The fork’s turn was stopped."
            }
        }
    }

    /// What of the fork's session decides its phase.
    struct Reading: Equatable {
        var isAttached = true
        var hasActiveTurn = false
        var hasOutbox = false
        var needsUser = false
        /// The host stopped, or its agent never started.
        var isBroken = false
        /// How the last turn ended; empty until one has.
        var outcome = ""
    }

    @Published private(set) var phase: Phase = .running
    let open: () -> Void
    private let dismiss: (BackgroundFork) -> Void
    /// The fork's pane, which stays awake while it is followed.
    private(set) var paneID: UUID?
    private let quietLimit: TimeInterval
    private var quiet: DispatchWorkItem?
    /// Whether the session it was forked from is on screen.
    private(set) var isInView = true
    private var subscriptions: Set<AnyCancellable> = []

    init(quietLimit: TimeInterval = 5, open: @escaping () -> Void, dismiss: @escaping (BackgroundFork) -> Void) {
        self.quietLimit = quietLimit
        self.open = open
        self.dismiss = dismiss
    }

    deinit { quiet?.cancel() }

    /// Whether `prompt` starts a turn to follow. A command may only act, and says nothing when done.
    static func follows(_ prompt: String) -> Bool { !prompt.hasPrefix("/") && !prompt.hasPrefix("!") }

    func close() { dismiss(self) }

    /// Follow `pane` until its first turn ends, or it leaves `panes` (closed).
    func follow(_ pane: SessionPane, in panes: AnyPublisher<[SessionPane], Never>) {
        paneID = pane.id
        let composer = pane.composer
        composer.$state
            .combineLatest(composer.$connection, composer.$outbox, pane.$activity)
            .map { state, connection, outbox, activity in
                var isBroken = !state.startupError.isEmpty
                if case .failed = connection { isBroken = true }
                return Reading(
                    isAttached: connection == .attached, hasActiveTurn: state.hasActiveTurn,
                    hasOutbox: !outbox.isEmpty, needsUser: activity == .waiting,
                    isBroken: isBroken, outcome: state.turnOutcome)
            }
            .removeDuplicates()
            .sink { [weak self] in self?.read($0) }
            .store(in: &subscriptions)
        let id = pane.id
        panes.filter { !$0.contains { $0.id == id } }
            .sink { [weak self] _ in self?.close() }
            .store(in: &subscriptions)
    }

    func read(_ reading: Reading) {
        // Only the first turn: what the fork does next is its own business.
        guard !phase.hasEnded else { return }
        quiet?.cancel()
        if reading.isBroken {
            move(to: .failed)
        } else if reading.needsUser {
            move(to: .waiting)
        } else {
            let isIdle = reading.isAttached && !reading.hasActiveTurn && !reading.hasOutbox
            switch reading.outcome {
            case "" where isIdle:
                // Between starting up and the turn, or cut off from the host mid-turn: not an
                // ending. Idle for good, the prompt was taken back before its turn began.
                move(to: .running)
                let work = DispatchWorkItem { [weak self] in self?.move(to: .stopped) }
                quiet = work
                DispatchQueue.main.asyncAfter(deadline: .now() + quietLimit, execute: work)
            case "failed" where isIdle, "interrupted" where isIdle: move(to: .failed)
            case "cancelled" where isIdle: move(to: .stopped)
            case _ where isIdle: move(to: .finished)
            default: move(to: .running)
            }
        }
    }

    private func move(to next: Phase) {
        if next != phase { phase = next }
        closeIfSeen()
    }

    func setInView(_ inView: Bool) {
        guard inView != isInView else { return }
        isInView = inView
        closeIfSeen()
    }

    private func closeIfSeen() {
        if phase.hasEnded && !isInView { close() }
    }
}

extension Workspace {
    /// Keep a line above `composer`'s editor on `pane`, a fork just sent off with a prompt.
    func followFork(_ pane: SessionPane, from composer: ComposerSession) {
        let fork = BackgroundFork(
            open: { [weak self, weak pane] in
                guard let self, let pane, self.panes.contains(where: { $0 === pane }) else { return NSSound.beep() }
                self.select(pane)
            },
            dismiss: { [weak composer] fork in
                if composer?.backgroundFork === fork { composer?.backgroundFork = nil }
            })
        composer.backgroundFork = fork
        fork.follow(pane, in: resources.$panes.eraseToAnyPublisher())
    }

    /// The session on screen a fork of `sessionID` was asked for from, else the selected one.
    func forkOrigin(sessionID: String) -> SessionPane? {
        panes.first {
            $0.sessionID == sessionID && (holdsSession($0.id) || peek.target?.paneID == $0.id)
        } ?? selectedPane
    }

    /// What is on screen changed: a followed fork's line goes once its ending has been there.
    /// Read a moment later, since a Space or grid change sets the selection and split in turn.
    func updateForkLinesInView() {
        guard panes.contains(where: { $0.composer.backgroundFork != nil }) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Every window shares the panes.
            let windows = self.presentations
            for pane in self.panes {
                pane.composer.backgroundFork?.setInView(windows.contains {
                    $0.holdsSession(pane.id) || $0.peek.target?.paneID == pane.id
                })
            }
        }
    }

    /// Neither end of a followed fork sleeps: the line would go with it, unseen.
    func isInFollowedFork(_ pane: SessionPane) -> Bool {
        pane.composer.backgroundFork != nil || panes.contains { $0.composer.backgroundFork?.paneID == pane.id }
    }
}

/// `BackgroundFork` as a line above the editor.
struct BackgroundForkLine: View {
    @ObservedObject var fork: BackgroundFork
    let foreground: Color
    let accent: Color
    /// Its key, or empty where the key would act on another session (Peek).
    let shortcut: String

    var body: some View {
        HStack(spacing: 7) {
            mark.frame(width: 12, height: 12)
            Text(fork.phase.text)
                .foregroundStyle(foreground.opacity(0.72))
                .lineLimit(1)
            Button(action: fork.open) {
                HStack(spacing: 5) {
                    Text("Open Fork")
                        .fontWeight(.medium)
                        .foregroundStyle(accent)
                    if !shortcut.isEmpty {
                        Text(shortcut)
                            .font(.system(size: 10))
                            .foregroundStyle(foreground.opacity(0.42))
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: fork.close) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(foreground.opacity(0.5))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss. The fork keeps running.")
            .accessibilityLabel("Dismiss")
        }
        .fixedSize()
    }

    @ViewBuilder private var mark: some View {
        switch fork.phase {
        case .running: MinimalArcSpinner(primary: accent, secondary: accent)
        case .waiting: symbol("exclamationmark.circle.fill", .pcodeAttention)
        case .finished: symbol("checkmark", foreground.opacity(0.6))
        case .failed: symbol("exclamationmark.triangle.fill", .pcodeError)
        case .stopped: symbol("stop.fill", foreground.opacity(0.5))
        }
    }

    private func symbol(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

/// The look of the lines floating above the editor.
struct ToastPill: ViewModifier {
    let surface: Color
    let isDark: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 11.5))
            .padding(.horizontal, 11)
            .padding(.vertical, 4)
            .background(
                // Rounds like a capsule on one line, and still fits two.
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(surface)
                    .shadow(color: .black.opacity(isDark ? 0.18 : 0.06), radius: 4, y: 1))
    }
}
