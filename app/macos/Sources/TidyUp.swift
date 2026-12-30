import SwiftUI

/// To Do's sessions that went quiet, offered for Done together. Those that may still need the
/// user say why, and are left alone unless picked by hand.
struct TidyUp: Identifiable {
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

    let id = UUID()
    let days: Int
    let items: [Item]

    var free: [Item] { items.filter { $0.hold == nil } }
    var held: [Item] { items.filter { $0.hold != nil } }

    static func quietFor(_ days: Int) -> String { "quiet for \(days == 1 ? "a day" : "\(days) days")" }
}

extension SidebarStore {
    /// The quiet ones of To Do's `rows`. Pins and sessions that run, failed or wait on the
    /// user are in plain sight and never offered.
    func tidyUp(_ rows: [SidebarRow], now: Date = Date()) -> TidyUp {
        let facts = rowFacts()
        let days = facts.doneAfterDays > 0 ? facts.doneAfterDays : SessionDone.tidyDays
        let items = rows.compactMap { row -> TidyUp.Item? in
            guard let id = row.sessionID, !id.isEmpty, !facts.starredIDs.contains(id) else { return nil }
            let used = facts.recentActivityDate(for: row)
            guard !SessionDone.isRecent(mark: facts.doneMarks[id], lastActivity: used, now: now, quietDays: days),
                  facts.activity(for: row) == .idle, facts.runningCommands(for: row) == 0 else { return nil }
            if case .pane(let pane) = row, pane.isBlank { return nil }
            let path = facts.historyByID[id]?.normalizedProjectPath ?? ""
            return .init(
                id: row.key, title: facts.displayTitle(for: row), project: (path as NSString).lastPathComponent,
                lastUsed: used, response: facts.responseDate(for: row),
                hold: facts.hold(for: row))
        }
        return TidyUp(days: days, items: items)
    }

    var todoRows: [SidebarRow] {
        guard groupMode == .todo else { return [] }
        return flatSections().first { $0.kind == .todo }?.entries.map(\.row) ?? []
    }
}

extension Workspace {
    /// Mark the `picked` sessions done. One that has replied since `tidyUp` was made, or can't be
    /// marked any more, is left alone. `automatically` is nil when the user left that as it was.
    func finish(_ tidyUp: TidyUp, picked: Set<String>, automatically: Bool?) {
        let facts = rowFacts
        let responses = Dictionary(tidyUp.items.map { ($0.id, $0.response) }, uniquingKeysWith: { first, _ in first })
        let rows = sidebarList.todoRows.filter { row in
            picked.contains(row.key) && responses[row.key] == .some(facts.responseDate(for: row))
                && sidebarList.doneAction(for: row) == .markDone
        }
        var decided: [String: Bool] = [:]
        for row in rows {
            guard let id = row.sessionID else { continue }
            settle(true, row: row, id: id)
            decided[id] = true
        }
        let history = resources.sessionHistory
        history.setDone(
            decided, needingAction: Set(decided.keys.filter { reviewItems[$0]?.snapshot.status.needsAction == true }))
        if let automatically { history.setAutoDone(automatically) }
    }
}

/// Under To Do's rows, while there is something to tidy.
struct TidyUpRow: View {
    let tidyUp: TidyUp
    let action: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("\(tidyUp.free.count) \(TidyUp.quietFor(tidyUp.days))")
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("Tidy Up…", action: action)
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .help("Review quiet sessions and mark them done")
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

struct TidyUpSheet: View {
    let tidyUp: TidyUp
    let wasAutomatic: Bool
    let finish: (_ picked: Set<String>, _ automatically: Bool?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String>
    @State private var automatically: Bool

    init(tidyUp: TidyUp, automatically: Bool, finish: @escaping (Set<String>, Bool?) -> Void) {
        self.tidyUp = tidyUp
        wasAutomatic = automatically
        self.finish = finish
        _picked = State(initialValue: Set(tidyUp.free.map(\.id)))
        _automatically = State(initialValue: automatically)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tidy Up").font(.headline)
                Text("You can still open them from Done.").font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    group("\(TidyUp.quietFor(tidyUp.days).capitalizedFirst)", tidyUp.free)
                    group("Might still need you", tidyUp.held)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            Toggle(isOn: $automatically) {
                Text("Do this automatically")
                Text("Never the ones that might need you")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(picked.isEmpty ? "Save" : "Mark \(picked.count) Done") {
                    dismiss()
                    finish(picked, automatically == wasAutomatic ? nil : automatically)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    @ViewBuilder private func group(_ title: String, _ items: [TidyUp.Item]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(items) { item in
                    Toggle(isOn: Binding { picked.contains(item.id) } set: { on in
                        if on { picked.insert(item.id) } else { picked.remove(item.id) }
                    }) {
                        Text(item.title).lineLimit(1)
                        detail(item).lineLimit(2)
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    private func detail(_ item: TidyUp.Item) -> Text {
        if let hold = item.hold { return Text(hold).foregroundStyle(Color.pcodeAttention) }
        let age = item.lastUsed?.formatted(.relative(presentation: .numeric))
        return Text([item.project, age].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
