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
        var hasActiveTurn = false
        var startupPending = false
        var hasOutbox = false
        var needsUser = false
        /// The host stopped, or its agent never started.
        var isBroken = false
        var outcome = ""
    }

    @Published private(set) var phase: Phase = .running
    let open: () -> Void
    private let dismiss: (BackgroundFork) -> Void
    private var started = false
    /// Whether the session it was forked from is on screen.
    private(set) var isInView = true
    private var subscriptions: Set<AnyCancellable> = []

    init(open: @escaping () -> Void, dismiss: @escaping (BackgroundFork) -> Void) {
        self.open = open
        self.dismiss = dismiss
    }

    func close() { dismiss(self) }

    /// Follow `pane` until its first turn ends, or it leaves `panes` (closed).
    func follow(_ pane: SessionPane, in panes: AnyPublisher<[SessionPane], Never>) {
        let composer = pane.composer
        composer.$state
            .combineLatest(composer.$connection, composer.$outbox, pane.$activity)
            .map { state, connection, outbox, activity in
                var isBroken = !state.startupError.isEmpty
                if case .failed = connection { isBroken = true }
                return Reading(
                    hasActiveTurn: state.hasActiveTurn, startupPending: state.startupPending,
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
        let next: Phase
        if reading.isBroken {
            next = .failed
        } else if reading.needsUser {
            next = .waiting
        } else if reading.hasActiveTurn || reading.hasOutbox || !started {
            // Starting up is not the turn: an idle moment after it doesn't end anything.
            if reading.hasActiveTurn && !reading.startupPending { started = true }
            next = .running
        } else {
            switch reading.outcome {
            case "failed", "interrupted": next = .failed
            case "cancelled": next = .stopped
            default: next = .finished
            }
        }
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

    /// The selection moved: a followed fork's line goes once its ending has been on screen.
    func updateForkLinesInView() {
        for pane in panes {
            pane.composer.backgroundFork?.setInView(pane.id == selected || sessionSplit.contains(pane.id))
        }
    }
}

/// `BackgroundFork` as a line above the editor.
struct BackgroundForkLine: View {
    @ObservedObject var fork: BackgroundFork
    let foreground: Color
    let accent: Color

    var body: some View {
        HStack(spacing: 7) {
            mark.frame(width: 12, height: 12)
            Text(fork.phase.text)
                .foregroundStyle(foreground.opacity(0.72))
                .lineLimit(1)
            Button("Open Fork", action: fork.open)
                .buttonStyle(.plain)
                .fontWeight(.medium)
                .foregroundStyle(accent)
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
