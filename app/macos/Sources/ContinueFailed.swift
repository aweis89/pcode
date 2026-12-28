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

    /// Only new failures bring the offer back, but Continue All acts on the entire set.
    var count: Int? {
        let count = failed.filter { !dismissed.contains($0) }.count
        return count >= Self.minimum ? failed.count : nil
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

/// Part of the sidebar layout: neither a failure nor its recovery moves or covers the answer.
struct ContinueFailedOffer: View {
    let workspace: Workspace
    @ObservedObject private var offer: FailedSessionsOffer
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    init(workspace: Workspace) {
        self.workspace = workspace
        offer = workspace.failedOffer
    }

    var body: some View {
        VStack(spacing: 0) {
            if offer.outcome != nil || offer.count != nil {
                card
            }
        }
        .onAppear { offer.follow(workspace) }
    }

    private var card: some View {
        Group {
            if let outcome = offer.outcome {
                Text(outcome)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let count = offer.count {
                VStack(spacing: 4) {
                    HStack(spacing: 6) {
                        SidebarFailureMark().accessibilityHidden(true)
                        Text("\(count) sessions failed")
                        Spacer(minLength: 0)
                        SidebarIconButton("xmark", help: "Dismiss") { offer.dismiss() }
                    }
                    HStack {
                        Text("All projects").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("Continue All") { workspace.continueAllFailed() }
                            .controlSize(.small)
                            .help("Continue every failed session from its last checkpoint, in every project and Space")
                            .accessibilityLabel("Continue all failed sessions across projects and Spaces")
                    }
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(surfaceColors.background, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}
