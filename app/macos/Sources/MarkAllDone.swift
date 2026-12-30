import SwiftUI

/// The sessions Mark All Done is about. Those that may still need the user say why, and are left
/// alone unless picked by hand.
struct MarkAllDone: Identifiable {
    struct Item: Identifiable {
        /// Its sidebar row's key.
        let id: String
        let title: String
        let project: String
        let lastUsed: Date?
        let response: Date?
        /// Why it may still need the user. Nil when nothing says so.
        let hold: String?
    }

    var id = UUID()
    /// Asked on coming to To Do, rather than for.
    let startsFresh: Bool
    let items: [Item]

    var free: [Item] { items.filter { $0.hold == nil } }
    var held: [Item] { items.filter { $0.hold != nil } }

    /// What is ticked, given the user's own `chosen` ones.
    func picked(_ chosen: [String: Bool]) -> Set<String> {
        Set(items.filter { chosen[$0.id] ?? ($0.hold == nil) }.map(\.id))
    }
}

extension SidebarStore {
    /// To Do's sessions as Mark All Done offers them. Pins and sessions that run, failed or wait
    /// on the user are in plain sight and not among them.
    func markAllDone(startsFresh: Bool = false) -> MarkAllDone {
        let facts = rowFacts()
        let items = todoRows.filter(marksDoneWithAll).compactMap { row -> MarkAllDone.Item? in
            guard let id = row.sessionID else { return nil }
            let path = facts.historyByID[id]?.normalizedProjectPath ?? ""
            return .init(
                id: row.key, title: facts.displayTitle(for: row), project: (path as NSString).lastPathComponent,
                lastUsed: facts.recentActivityDate(for: row), response: facts.responseDate(for: row),
                hold: facts.hold(for: row))
        }
        return MarkAllDone(startsFresh: startsFresh, items: items)
    }
}

extension Workspace {
    /// Change the sidebar's view by hand. To Do starts with an offer to clear it: what
    /// collected there since it was last used was never up for deciding.
    func chooseSidebarView(_ mode: SidebarGroupMode) {
        guard sidebarList.groupMode != mode else { return }
        sidebarList.setGroupMode(mode)
        guard mode == .todo else { return }
        // Once the menu has closed and the view has its rows.
        DispatchQueue.main.async { [weak self] in self?.offerFreshStart() }
    }

    func offerFreshStart() { reviewAllDone(startsFresh: true) }
    func reviewAllDone() { reviewAllDone(startsFresh: false) }

    /// Ask which to mark done. It opens with what is known, and follows as Git says which changes
    /// were merged since.
    private func reviewAllDone(startsFresh: Bool) {
        guard sidebarList.groupMode == .todo, sidebarList.markingAllDone == nil else { return }
        let offer = sidebarList.markAllDone(startsFresh: startsFresh)
        guard !(startsFresh ? offer.free : offer.items).isEmpty else { return }
        sidebarList.markingAllDone = offer
        resources.sessionHistory.findHolds(fresh: true) { [weak self] in
            guard let list = self?.sidebarList, list.markingAllDone?.id == offer.id else { return }
            var latest = list.markAllDone(startsFresh: startsFresh)
            latest.id = offer.id
            list.markingAllDone = latest
        }
    }

    /// Mark the `picked` sessions done. One that has replied since `offer` was made, or can't be
    /// marked any more, is left alone.
    func finish(_ offer: MarkAllDone, picked: Set<String>) {
        let facts = rowFacts
        let responses = Dictionary(offer.items.map { ($0.id, $0.response) }, uniquingKeysWith: { first, _ in first })
        let rows = sidebarList.todoRows.filter { row in
            picked.contains(row.key) && responses[row.key] == .some(facts.responseDate(for: row))
                && sidebarList.marksDoneWithAll(row)
        }
        var decided: [String: Bool] = [:]
        for row in rows {
            guard let id = row.sessionID else { continue }
            settle(true, row: row, id: id)
            decided[id] = true
        }
        resources.sessionHistory.setDone(
            decided, needingAction: Set(decided.keys.filter { reviewItems[$0]?.snapshot.status.needsAction == true }))
    }
}

struct MarkAllDoneSheet: View {
    @ObservedObject var list: SidebarStore
    /// What it opened with.
    let first: MarkAllDone
    let finish: (_ offer: MarkAllDone, _ picked: Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    /// The user's own ticks. The others follow what is known of each session.
    @State private var chosen: [String: Bool] = [:]

    private var offer: MarkAllDone { list.markingAllDone ?? first }
    private var picked: Set<String> { offer.picked(chosen) }

    var body: some View {
        let offer = offer, picked = picked
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(offer.startsFresh ? "Start fresh?" : "Mark All Done").font(.headline)
                Text("You can still open them from Done, at the bottom of the sidebar.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    group("Might still need you", offer.held, picked)
                    group("Nothing waiting on you", offer.free, picked)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A lazy stack can't say how tall it is.
            .frame(height: min(360, CGFloat(offer.items.count) * 41 + (offer.held.isEmpty || offer.free.isEmpty ? 26 : 58)))
            HStack {
                Spacer()
                Button(offer.startsFresh ? "Keep Them" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Mark \(picked.count) Done") {
                    dismiss()
                    finish(offer, picked)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    @ViewBuilder private func group(
        _ title: String, _ items: [MarkAllDone.Item], _ picked: Set<String>
    ) -> some View {
        if !items.isEmpty {
            let ids = Set(items.map(\.id)), all = ids.isSubset(of: picked)
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(all ? "Deselect All" : "Select All") {
                    for id in ids { chosen[id] = !all }
                }
                .buttonStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("\(all ? "Deselect" : "Select") all: \(title)")
            }
            .padding(.top, 4)
            ForEach(items) { item in
                Toggle(isOn: Binding { picked.contains(item.id) } set: { chosen[item.id] = $0 }) {
                    Text(item.title).lineLimit(1)
                    detail(item).lineLimit(1)
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func detail(_ item: MarkAllDone.Item) -> Text {
        if let hold = item.hold { return Text(hold).foregroundStyle(Color.pcodeAttention) }
        let age = item.lastUsed?.formatted(.relative(presentation: .numeric))
        return Text([item.project, age].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
    }
}
