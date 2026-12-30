import SwiftUI

/// How many files a session changed, or how many attachments it has: the head of its pill in the
/// title bar. When the total goes up, it lifts and glows once, then is still again.
struct OutputCounter: View {
    let symbol: String
    let total: Int
    let isLit: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
            Text(verbatim: "\(total)")
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(total)))
        }
        .fontWeight(.semibold)
        .foregroundStyle(.primary)
        .padding(.horizontal, 7)
        .frame(height: SessionOutputPill.height)
        .background {
            Capsule(style: .continuous).fill(.primary.opacity(0.085))
            Capsule(style: .continuous).fill(glow).opacity(isLit ? 1 : 0)
        }
        .overlay {
            Capsule(style: .continuous).strokeBorder(
                .linearGradient(
                    colors: [.white.opacity(isLit ? 0.8 : 0.26), .clear, .white.opacity(0.15)],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 0.7)
        }
        .shadow(color: .blue.opacity(isLit ? 0.5 : 0), radius: 5)
        .scaleEffect(isLit && !reduceMotion ? 1.12 : 1)
        .animation(Motion.outputCount(reduceMotion: reduceMotion), value: total)
        // Lifted, it lies over what follows it in the pill.
        .zIndex(1)
    }

    /// Dark enough for white text, or pale enough for black.
    private var glow: LinearGradient {
        let colors: [Color] = colorScheme == .dark
            ? [Color(red: 0, green: 0.46, blue: 0.74), .indigo]
            : [Color(red: 0.65, green: 0.92, blue: 1), Color(red: 0.61, green: 0.67, blue: 1)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// Which rises of a total are news. Opening a session loads its totals, and reconnecting to one
/// empties and refills them; neither is.
struct OutputRises {
    /// How long a session's totals may take to load once it is on screen.
    static let loading: TimeInterval = 3
    /// Totals can still catch up this long after a turn ends.
    static let settling: TimeInterval = 5
    /// Empty for less than this is a reload, for longer a new conversation.
    static let reloading: TimeInterval = 3

    private let openedAt: Date
    private var total: Int
    private var emptiedAt: Date?
    private var workedAt: Date?

    init(total: Int, now: Date = Date()) {
        openedAt = now
        self.total = total
    }

    mutating func stoppedWorking(now: Date = Date()) { workedAt = now }

    /// Take the new total, and say whether it is worth a look.
    mutating func isNews(_ next: Int, isWorking: Bool, now: Date = Date()) -> Bool {
        guard next > 0 else {
            if emptiedAt == nil { emptiedAt = now }
            return false
        }
        if let emptiedAt, now.timeIntervalSince(emptiedAt) >= Self.reloading { total = 0 }
        emptiedAt = nil
        defer { total = next }
        guard next > total, now.timeIntervalSince(openedAt) >= Self.loading else { return false }
        return isWorking || workedAt.map { now.timeIntervalSince($0) < Self.settling } ?? false
    }
}

/// Draws nothing. Lights `isLit` when the session's work raises `total`, for the
/// `OutputCounter` that shows it. Goes in a background that stays while there is no counter.
struct OutputRiseWatcher: View {
    @ObservedObject var pane: SessionPane
    let total: Int
    @Binding var isLit: Bool
    @State private var rises: OutputRises
    @State private var arrivals = 0
    /// Arrivals already shown: the task below runs again whenever this comes back on screen.
    @State private var shown = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(pane: SessionPane, total: Int, isLit: Binding<Bool>) {
        self.pane = pane
        self.total = total
        _isLit = isLit
        _rises = State(initialValue: OutputRises(total: total))
    }

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: pane.isTurnInFlight) { _, isWorking in
                if !isWorking { rises.stoppedWorking() }
            }
            .onChange(of: total) { _, total in
                if rises.isNews(total, isWorking: pane.isTurnInFlight) { arrivals += 1 }
            }
            // Each arrival restarts the wait, so a burst is one longer glow.
            .task(id: arrivals) {
                guard arrivals > shown else { return }
                shown = arrivals
                withAnimation(Motion.outputGlow(isLit: true, reduceMotion: reduceMotion)) { isLit = true }
                guard (try? await Task.sleep(for: .seconds(Motion.outputGlowHold))) != nil else { return }
                withAnimation(Motion.outputGlow(isLit: false, reduceMotion: reduceMotion)) { isLit = false }
            }
            // Off screen part way through, it would come back lit.
            .onDisappear { isLit = false }
    }
}
