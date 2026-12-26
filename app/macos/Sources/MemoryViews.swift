import AppKit
import SwiftUI

extension MemoryEntry.Scope {
    /// Where the memory applies, for a caption.
    func label(profileName: (UUID) -> String?) -> String {
        switch self {
        case .shared: "Every project"
        case .profile(let id): "Every project in \(UUID(uuidString: id).flatMap(profileName) ?? "a deleted profile")"
        case .project(let path): (path as NSString).lastPathComponent
        }
    }
}

/// The title bar's request button: there only while an agent wants something remembered.
struct MemoryButton: View {
    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject var workspace: Workspace

    var body: some View {
        let pending = center.pending
        let here = pending.filter { $0.sourceSession == workspace.selectedPane?.sessionID }.count
        let presented = Binding(
            get: { center.presenter == ObjectIdentifier(workspace) },
            set: { center.setPresented($0, by: workspace) })
        let help = Self.help(count: pending.count, here: here)
        Button { presented.wrappedValue.toggle() } label: {
            Image(systemName: "brain")
                .font(ChromeStyle.titleBarIconFont)
                .frame(width: ChromeStyle.titleBarIconWidth, height: ChromeStyle.titleBarControlHeight)
                .overlay(alignment: .topTrailing) {
                    if let label = Unread.badgeLabel(pending.count) {
                        Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(Color.pcodeOnAccent)
                            .padding(.horizontal, 3).frame(minWidth: 13, minHeight: 13)
                            .background(Color.accentColor, in: Capsule())
                            .offset(x: 1, y: 0)
                    }
                }
                .contentShape(Rectangle())
        }
        // Lit when the session on screen is the one asking; the badge alone means another is.
        .buttonStyle(TitleBarButtonStyle(active: presented.wrappedValue, accented: here > 0))
        .help(help)
        .accessibilityLabel(help)
        .popover(isPresented: presented) { MemoryRequestsView(workspace: workspace) }
    }

    static func help(count: Int, here: Int) -> String {
        let requests = "\(count) memory request\(count == 1 ? "" : "s")"
        return here > 0 && count > here ? "\(requests), \(here) from this session"
            : here > 0 ? "\(requests) from this session" : requests
    }
}

/// Requests waiting for the user, the selected session's first.
struct MemoryRequestsView: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject private var center = MemoryCenter.shared

    var body: some View {
        let session = workspace.selectedPane?.sessionID
        let here = center.pending.filter { $0.sourceSession == session }
        let others = center.pending.filter { $0.sourceSession != session }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Memory requests").font(.headline)
                Spacer()
                Button("All Memory…") {
                    center.setPresented(false, by: workspace)
                    DispatchQueue.main.async { workspace.showingMemory = true }
                }
                .controlSize(.small)
            }
            if here.isEmpty, others.isEmpty {
                Text("Nothing is waiting for you.").foregroundStyle(.secondary)
            } else {
                Text("Agents carry on while these wait. An approved one reaches sessions with their next message.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        section("From this session", here)
                        section(here.isEmpty ? nil : "From other sessions", others)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            MemoryNotice()
        }
        .padding(14)
        .frame(width: 400)
        .onDisappear { center.clearNotice() }
    }

    @ViewBuilder private func section(_ title: String?, _ entries: [MemoryEntry]) -> some View {
        if !entries.isEmpty {
            if let title { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            ForEach(entries) { MemoryRequestCard(entry: $0, workspace: workspace) }
        }
    }
}

/// One request: what would change, where it applies, who asked, and the two answers.
struct MemoryRequestCard: View {
    let entry: MemoryEntry
    let workspace: Workspace
    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(actionLabel).fontWeight(.medium)
                Text("·")
                Text(entry.scope.label { profiles.profile(id: $0)?.name })
                if !entry.sourceProject.isEmpty, entry.scope != .project(entry.sourceProject) {
                    Text("· from \((entry.sourceProject as NSString).lastPathComponent)")
                }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if entry.action == .update, let old = center.target(of: entry) {
                Text(old.body.isEmpty ? old.title : "\(old.title)\n\(old.body)")
                    .strikethrough().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(entry.title).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
            if !entry.body.isEmpty {
                Text(entry.action == .remove ? "Why: \(entry.body)" : entry.body)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !entry.sourceSession.isEmpty, entry.sourceSession != workspace.selectedPane?.sessionID {
                    Button("Open Session") {
                        center.setPresented(false, by: workspace)
                        workspace.showingMemory = false
                        _ = workspace.openSessionFromNotification(
                            sessionID: entry.sourceSession, allowWorkspaceFallback: false)
                    }
                    .buttonStyle(.link)
                }
                Spacer()
                Button("Decline") { center.decline(entry) }
                Button("Approve") { center.approve(entry) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .disabled(center.busy.contains(entry.id))
        }
        .textSelection(.enabled)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private var actionLabel: String {
        switch entry.action {
        case .add: "Remember"
        case .update: "Change"
        case .remove: "Forget"
        }
    }
}

/// What the last change did, with Undo, or why it failed.
struct MemoryNotice: View {
    @ObservedObject private var center = MemoryCenter.shared

    var body: some View {
        if let failure = center.failure {
            Text(failure).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        } else if let change = center.lastChange {
            HStack {
                Text(change.text).lineLimit(1).truncationMode(.tail)
                Spacer()
                Button("Undo") { center.undo() }.controlSize(.small).disabled(center.busy.contains(change.id))
            }
            .font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Everything sessions remember: search, edit, delete, and settle requests.
struct MemorySheet: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var query = ""
    @State private var editing: String?
    @State private var titleDraft = ""
    @State private var bodyDraft = ""

    struct Group: Identifiable, Equatable {
        let scope: MemoryEntry.Scope
        let title: String
        let entries: [MemoryEntry]
        var id: MemoryEntry.Scope { scope }
    }

    /// Active entries by where they apply: everywhere first, then projects by name.
    static func groups(_ entries: [MemoryEntry], query: String, profileName: (UUID) -> String?) -> [Group] {
        let shown = entries.filter { $0.status == .active && $0.matches(query) }
        func rank(_ scope: MemoryEntry.Scope) -> Int {
            switch scope {
            case .shared: 0
            case .profile: 1
            case .project: 2
            }
        }
        // By scope, not label: two repositories can share a folder name.
        var order: [MemoryEntry.Scope] = []
        for entry in shown where !order.contains(entry.scope) { order.append(entry.scope) }
        let labels = order.map { ($0, $0.label(profileName: profileName)) }
        let repeated = Dictionary(grouping: labels, by: \.1).filter { $0.value.count > 1 }.keys
        return labels
            .sorted { (rank($0.0), $0.1.lowercased()) < (rank($1.0), $1.1.lowercased()) }
            .map { scope, label in
                var name = label
                if repeated.contains(label), case .project(let path) = scope { name = Paths.abbreviate(path) }
                return Group(scope: scope, title: name, entries: shown.filter { $0.scope == scope })
            }
    }

    var body: some View {
        let groups = Self.groups(center.entries, query: query) { profiles.profile(id: $0)?.name }
        let pending = center.pending.filter { $0.matches(query) }
        let declined = center.entries.filter { $0.status == .declined && $0.matches(query) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Memory").font(.headline)
                Spacer()
                TextField("Filter", text: $query).textFieldStyle(.roundedBorder).frame(width: 200)
            }
            Text("Lessons agents saved for later sessions. Each session starts with the ones for its project.")
                .font(.caption).foregroundStyle(.secondary)
            if groups.isEmpty, pending.isEmpty, declined.isEmpty {
                Text(query.isEmpty ? "Nothing is saved yet." : "No memory matches.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !pending.isEmpty {
                        Section("Waiting for you") {
                            ForEach(pending) { MemoryRequestCard(entry: $0, workspace: workspace) }
                        }
                    }
                    ForEach(groups) { group in
                        Section(group.title) { ForEach(group.entries) { row($0) } }
                    }
                    // Agents can't ask for these again, so say which they are.
                    if !declined.isEmpty {
                        Section("Declined") { ForEach(declined) { row($0) } }
                    }
                }
                .listStyle(.inset)
            }
            MemoryNotice()
            HStack {
                Button("Show Files") { NSWorkspace.shared.open(center.root) }
                Spacer()
                Button("Done") { workspace.showingMemory = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 640, height: 520)
        .onDisappear { center.clearNotice() }
    }

    @ViewBuilder private func row(_ entry: MemoryEntry) -> some View {
        if editing == entry.id {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Lesson", text: $titleDraft).textFieldStyle(.roundedBorder)
                TextEditor(text: $bodyDraft).font(.callout).frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.15)))
                HStack {
                    Spacer()
                    Button("Cancel") { editing = nil }
                    Button("Save") {
                        center.edit(entry, title: titleDraft, body: bodyDraft) { editing = nil }
                    }
                    .disabled(titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .controlSize(.small)
                .disabled(center.busy.contains(entry.id))
            }
        } else {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).fixedSize(horizontal: false, vertical: true)
                    if !entry.body.isEmpty {
                        Text(entry.body).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(6).fixedSize(horizontal: false, vertical: true)
                    }
                    if let date = ScheduleStore.parseStamp(entry.updatedAt) {
                        Text("Saved \(date.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .textSelection(.enabled)
                Spacer(minLength: 8)
                Menu {
                    if entry.status == .active {
                        Button("Edit…") {
                            titleDraft = entry.title
                            bodyDraft = entry.body
                            editing = entry.id
                        }
                    }
                    if !entry.sourceSession.isEmpty {
                        Button("Open the Session That Saved It") {
                            workspace.showingMemory = false
                            _ = workspace.openSessionFromNotification(
                                sessionID: entry.sourceSession, allowWorkspaceFallback: false)
                        }
                    }
                    Divider()
                    Button("Delete", role: .destructive) { center.delete(entry) }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Actions for \(entry.title)")
            }
            .disabled(center.busy.contains(entry.id))
        }
    }
}

/// Settings › Profiles › Memory.
struct ProfileMemorySection: View {
    @ObservedObject var store: ProfileStore
    let profile: Profile

    var body: some View {
        let current = store.profile(id: profile.id) ?? profile
        Section {
            if !current.isDefault {
                Picker("Global memory", selection: Binding(
                    get: { current.ownMemory },
                    set: { store.setOwnMemory($0, for: profile.id) })
                ) {
                    Text("Shared by all profiles").tag(false)
                    Text("Only this profile’s own").tag(true)
                }
            }
            Picker("When agents save", selection: Binding(
                get: { current.memorySaving },
                set: { store.setMemorySaving($0, for: profile.id) })
            ) {
                ForEach(MemorySaving.allCases) { Text($0.label).tag($0) }
            }
            .settingsAnchor("profiles.memory")
        } header: {
            Text("Memory")
        } footer: {
            Text(current.ownMemory
                ? "Sessions in this profile neither see nor add to the memory other profiles share."
                : "Requests wait in the title bar and never hold up the agent.")
                .settingsFooter()
        }
    }
}
