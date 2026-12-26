import Combine
import SwiftUI

/// The offer to continue every failed session at once, as after the network drops: what has
/// failed, whether the user put the offer away, and how the last one went.
@MainActor
final class FailedSessionsOffer: ObservableObject {
    /// One failure is what the notice above its own editor is for.
    nonisolated static let minimum = 2

    /// Sessions `/continue` would pick up again, by row key.
    @Published private(set) var failed: [String] = []
    /// Failures the user closed the offer on.
    @Published private(set) var dismissed: Set<String> = []
    /// Stands in for the offer after a click, while the sessions get going.
    @Published private(set) var outcome: String?
    private var subscription: AnyCancellable?
    private var current: () -> [String] = { [] }

    /// Keep `failed` up to date with `workspace`, which publishes for far more than failures:
    /// look a few times a second at most.
    func follow(_ workspace: Workspace) {
        current = { [weak workspace] in workspace?.sidebarList.continuableRows.map(\.key) ?? [] }
        subscription = workspace.objectWillChange
            .throttle(for: .milliseconds(300), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        refresh()
    }

    func refresh() { update(failed: current()) }

    /// How many failures to offer, or nil for none.
    var count: Int? {
        let count = failed.filter { !dismissed.contains($0) }.count
        return count >= Self.minimum ? count : nil
    }

    func dismiss() { dismissed.formUnion(failed) }

    func update(failed next: [String]) {
        if next != failed { failed = next }
        // A session that got going again and then fails is a new failure.
        let kept = dismissed.intersection(next)
        if kept != dismissed { dismissed = kept }
    }

    func continued(_ count: Int, missed: [String]) {
        dismissed.formUnion(missed)
        let outcome = Self.outcome(continued: count, missed: missed.count)
        self.outcome = outcome
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.outcome == outcome else { return }
            refresh()
            self.outcome = nil
        }
    }

    nonisolated static func outcome(continued: Int, missed: Int) -> String {
        let reached = continued == 0
            ? "Nothing continued" : "Continuing \(continued) session\(continued == 1 ? "" : "s")"
        return missed == 0 ? reached : "\(reached), couldn’t reach \(missed)"
    }
}

extension SidebarRowFacts {
    /// Whether `/continue` would pick `row`'s failed turn up again. Not every row that shows
    /// a failure: a host that wouldn't start may have no failed turn, and `/continue` would
    /// ask a finished one again; a lapsed sign-in only fails the same way.
    func canContinueFailure(_ row: SidebarRow) -> Bool {
        guard let id = row.sessionID, activity(for: row) == .failed else { return false }
        var host = hosts[id]
        switch row {
        case .pane(let pane):
            host = pane.hostStatus ?? host
            let composer = pane.composer
            guard composer.state.failedAuthProvider.isEmpty, !composer.continueWaiting else { return false }
        case .hosted(let hosted): host = hosted.host
        case .dormant, .recent: break
        }
        guard SidebarStatus.currentFailureToken(host: host, info: historyByID[id]) != nil else { return false }
        // Not work the user is done with, or left behind long ago.
        return !isMarkedDoneOrQuiet(id, row: row)
    }
}

extension SidebarStore {
    /// Every session whose failed turn can be continued, in any project or Space.
    var continuableRows: [SidebarRow] {
        let facts = rowFacts()
        var seen: Set<String> = []
        return allProjectGroups.flatMap { group in
            group.visualRows.filter { row in
                // A hidden project only speaks up for what is open.
                if group.isHidden { guard case .pane = row else { return false } }
                return seen.insert(row.key).inserted && facts.canContinueFailure(row)
            }
        }
    }
}

extension Workspace {
    /// `/continue` in every session that failed, opening those that aren't without showing them.
    @MainActor func continueAllFailed() {
        var missed: [String] = []
        let rows = sidebarList.continuableRows
        for row in rows {
            guard let pane = paneToContinue(row) else {
                missed.append(row.key)
                continue
            }
            pane.composer.continueFailedTurn()
        }
        failedOffer.continued(rows.count - missed.count, missed: missed)
    }

    /// Nil for a session another process holds, such as `pcode` in a plain terminal: opening
    /// that would continue a copy of it.
    @MainActor private func paneToContinue(_ row: SidebarRow) -> SessionPane? {
        guard let id = row.sessionID else { return nil }
        let hosted = resources.allHostStatuses[id] != nil
        if case .pane(let pane) = row {
            // Its host is running but can't be used: `/continue` would only sit unsent.
            guard !pane.composer.hostRefused else { return nil }
            if case .failed = pane.composer.connection, !hosted, SessionInfo.isOpen(id) { return nil }
            return pane
        }
        if hosted { return attachInBackground(row) }
        guard let info = resources.sessionHistory.historyByID[id], !SessionInfo.isOpen(id) else { return nil }
        return open(info, select: false)
    }
}

/// Drops from under the title bar once several sessions have failed. Over the content rather
/// than in the title bar, so that a failure never moves the session names or a transcript.
struct ContinueFailedOffer: View {
    let workspace: Workspace
    @ObservedObject private var offer: FailedSessionsOffer
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(workspace: Workspace) {
        self.workspace = workspace
        offer = workspace.failedOffer
    }

    var body: some View {
        let count = offer.count
        ZStack(alignment: .top) {
            if let outcome = offer.outcome {
                pill(border: surfaceColors.divider) {
                    Text(outcome).padding(.trailing, 6)
                }
                .transition(.opacity)
            } else if let count {
                pill(border: Color.pcodeError.opacity(0.45)) {
                    Circle().fill(Color.pcodeError).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text("\(count) sessions failed").fixedSize()
                    Button("Continue All") { workspace.continueAllFailed() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help("Continue every failed session from its last checkpoint, in every project")
                        .accessibilityLabel("Continue all failed sessions")
                    Button { offer.dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: count != nil)
        .animation(.easeOut(duration: 0.2), value: offer.outcome)
        .onAppear { offer.follow(workspace) }
    }

    private func pill(border: Color, @ViewBuilder _ content: () -> some View) -> some View {
        // A continuous capsule's hairline draws stray ticks at its ends.
        let shape = Capsule(style: .circular)
        return HStack(spacing: 8, content: content)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(surfaceColors.foreground.opacity(0.9))
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(height: 32)
            .background(
                shape.fill(surfaceColors.background)
                    .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 3))
            .overlay(shape.strokeBorder(border, lineWidth: 1).allowsHitTesting(false))
    }
}
