import AppKit
import SwiftUI

/// Settings › Memory: how each profile saves, and everything sessions remember, to search,
/// edit, delete, and settle requests.
struct MemorySettingsPane: View {
    static let tab = SettingsPane.memory.rawValue

    @ObservedObject private var center = MemoryCenter.shared
    @ObservedObject private var store = ProfileStore.shared
    @State private var query = ""
    @State private var editing: String?
    @State private var titleDraft = ""
    @State private var bodyDraft = ""
    @State private var sessionMissing = false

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

    /// The profiles whose sessions read a group, or nil when its title says so or there is only one.
    static func readers(
        of scope: MemoryEntry.Scope, profiles: [Profile], projectProfile: (String) -> Profile
    ) -> String? {
        guard profiles.count > 1 else { return nil }
        switch scope {
        case .shared: return profiles.filter { !$0.ownMemory }.map(\.name).formatted(.list(type: .and))
        case .profile: return nil
        case .project(let path): return path.hasPrefix("/") ? projectProfile(path).name : nil
        }
    }

    var body: some View {
        let groups = Self.groups(center.entries, query: query) { store.profile(id: $0)?.name }
        let declined = center.entries.filter { $0.status == .declined && $0.matches(query) }
        Form {
            savingSection
            if !center.pending.isEmpty {
                Section {
                    ForEach(center.pending) { entry in
                        MemoryRequestCard(entry: entry, openSession: { openSession($0) }, ask: { ask(entry) })
                    }
                } header: {
                    HStack {
                        Text("Waiting for You")
                        Spacer()
                        reviewWithConductorControl
                    }
                }
            }
            lessonsSection(isEmpty: groups.isEmpty && declined.isEmpty)
            ForEach(groups) { group in
                Section {
                    ForEach(group.entries) { row($0) }
                } header: {
                    header(group)
                }
            }
            if !declined.isEmpty {
                Section {
                    ForEach(declined) { row($0) }
                } header: {
                    Text("Declined")
                } footer: {
                    Text("Agents can't ask for these again unless you delete them here.").settingsFooter()
                }
            }
            Section {
                SettingsResetRow(
                    title: "Reset memory settings",
                    detail: "Return memory saving preferences for every profile to their defaults. Saved lessons are kept.",
                    disabled: Self.isSavingAtDefaults(profiles: store.profiles)
                ) {
                    for profile in store.profiles {
                        if profile.memorySaving != .standard {
                            store.setMemorySaving(.standard, for: profile.id)
                        }
                        if !profile.isDefault && profile.ownMemory {
                            store.setOwnMemory(false, for: profile.id)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        // Pinned, so Undo is in reach wherever the deleted row was.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if center.failure != nil || center.lastChange != nil {
                MemoryNotice().padding(.horizontal, 20).padding(.vertical, 10).background(.bar)
            }
        }
        .alert("That session couldn't be opened", isPresented: $sessionMissing) {} message: {
            Text("It may have been deleted.")
        }
        .onChange(of: center.entries.map(\.id)) { _, ids in
            // Deleted by an agent mid-edit: its form is gone, so free the other rows.
            if let id = editing, !ids.contains(id) { editing = nil }
        }
        .onDisappear { center.clearNotice() }
    }

    static func isSavingAtDefaults(profiles: [Profile]) -> Bool {
        profiles.allSatisfy { profile in
            profile.memorySaving == .standard && (profile.isDefault || !profile.ownMemory)
        }
    }

    private var savingSection: some View {
        Section {
            ForEach(store.profiles) { profile in
                LabeledContent(store.profiles.count > 1 ? profile.name : "When agents save") {
                    HStack(spacing: 8) {
                        if !profile.isDefault {
                            Picker("Global memory for \(profile.name)", selection: Binding(
                                get: { profile.ownMemory },
                                set: { store.setOwnMemory($0, for: profile.id) })
                            ) {
                                Text("Shared global memory").tag(false)
                                Text("Its own global memory").tag(true)
                            }
                        }
                        Picker("When agents save in \(profile.name)", selection: Binding(
                            get: { profile.memorySaving },
                            set: { store.setMemorySaving($0, for: profile.id) })
                        ) {
                            ForEach(MemorySaving.allCases) { Text($0.label).tag($0) }
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        } header: {
            Text("Saving").settingsAnchor("memory.saving")
        } footer: {
            Text(store.profiles.count > 1
                ? "Lessons agents save for later sessions. Global memory reaches every project; a profile with its own neither sees nor adds to the shared one. Requests wait below and in the title bar, and never hold up the agent."
                : "Lessons agents save for later sessions. Requests wait below and in the title bar, and never hold up the agent.")
                .settingsFooter()
        }
    }

    private func lessonsSection(isEmpty: Bool) -> some View {
        Section {
            HStack {
                TextField("Filter", text: $query, prompt: Text("Filter"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                Button("Show Files") { NSWorkspace.shared.open(center.root) }
            }
            .settingsAnchor("memory.lessons")
            if isEmpty {
                Text(query.isEmpty ? "Nothing is saved yet." : "No memory matches.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Saved Lessons")
        } footer: {
            Text("What agents saved for later sessions. Each session starts with the global ones and those for its project.")
                .settingsFooter()
        }
    }

    private func header(_ group: Group) -> some View {
        HStack(spacing: 6) {
            Text(group.title)
            if let names = Self.readers(
                of: group.scope, profiles: store.profiles, projectProfile: { store.profile(forProject: $0) }) {
                Label(names, systemImage: SettingsPane.profiles.symbol)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help("Read by sessions in \(names)")
                    .accessibilityLabel("Profile: \(names)")
            }
        }
    }

    private func openSession(_ id: String) {
        // Found before anything comes forward, or a missing one would just cover this window.
        guard let target = WorkspaceController.navigationWorkspace(),
              let pane = target.openSessionFromNotification(sessionID: id, allowWorkspaceFallback: false)
        else { return sessionMissing = true }
        target.presentation(for: pane).window?.makeKeyAndOrderFront(nil)
    }

    private func ask(_ entry: MemoryEntry) {
        guard let target = WorkspaceController.navigationWorkspace(), let pane = target.askAbout(entry)
        else { return }
        target.presentation(for: pane).window?.makeKeyAndOrderFront(nil)
    }

    private var conductorWorkspace: Workspace? {
        guard let nav = WorkspaceController.navigationWorkspace() else { return nil }
        if let presenter = nav.resources.conductorPresenter, presenter.conductor.isPoppedOut {
            return presenter
        }
        return nav
    }

    @ViewBuilder private var reviewWithConductorControl: some View {
        let target = conductorWorkspace
        let currentProfileID = target?.conductorProfileID ?? Conductor.loadProfileID()
        let buckets = MemoryEntry.pendingCountsByProfile(
            center.pending, profiles: store.profiles, projectProfile: { store.profile(forProject: $0) })
        let disabled = target == nil || target?.isConductorRunning == true
        let helpText = target?.isConductorRunning == true
            ? "The agent is busy with another turn"
            : "Analyze pending requests, clear stale ones, and summarize the rest"
        if buckets.count > 1, !buckets.contains(where: { $0.count == center.pending.count }) {
            Menu {
                ForEach(buckets, id: \.profile.id) { bucket in
                    Button("Review \(bucket.profile.name) (\(bucket.count))") {
                        reviewWithConductor(profileID: bucket.profile.id)
                    }
                }
            } label: {
                Label("Review with Agent", systemImage: Conductor.systemImage)
            }
            .controlSize(.small)
            .disabled(disabled)
            .help(helpText)
        } else {
            let profileID = MemoryEntry.reviewProfileID(
                for: center.pending,
                currentProfileID: currentProfileID,
                profiles: store.profiles,
                projectProfile: { store.profile(forProject: $0) })
            Button { reviewWithConductor(profileID: profileID) } label: {
                Label("Review with Agent", systemImage: Conductor.systemImage)
            }
            .controlSize(.small)
            .disabled(disabled)
            .help(helpText)
        }
    }

    private func reviewWithConductor(profileID: UUID?) {
        guard let target = conductorWorkspace, !target.isConductorRunning else { return }
        target.reviewMemoryRequests(forProfile: profileID)
        if !target.conductor.isPoppedOut {
            target.window?.makeKeyAndOrderFront(nil)
        }
    }

    @ViewBuilder private func row(_ entry: MemoryEntry) -> some View {
        if editing == entry.id {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Lesson", text: $titleDraft).labelsHidden().textFieldStyle(.roundedBorder)
                TextEditor(text: $bodyDraft).font(.callout).frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.15)))
                HStack {
                    Spacer()
                    Button("Cancel") { editing = nil }
                    Button("Save") {
                        center.edit(entry, title: titleDraft, body: bodyDraft) {
                            if editing == entry.id { editing = nil }
                        }
                    }
                    .disabled(titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .controlSize(.small)
            }
            .disabled(center.busy.contains(entry.id))
        } else {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).fixedSize(horizontal: false, vertical: true)
                    if !entry.body.isEmpty {
                        Text(entry.body).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(6).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        if let date = ScheduleStore.parseStamp(entry.updatedAt) {
                            Text("Saved \(date.formatted(date: .abbreviated, time: .omitted))")
                                .foregroundStyle(.tertiary)
                        }
                        if !entry.sourceSession.isEmpty {
                            Button("Open Session") { openSession(entry.sourceSession) }
                                .buttonStyle(.link)
                                .help("Open the session that saved it")
                        }
                        MemoryAskButton { ask(entry) }
                    }
                    .font(.caption)
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                if entry.status == .active {
                    Button("Edit…") {
                        titleDraft = entry.title
                        bodyDraft = entry.body
                        editing = entry.id
                    }
                    .controlSize(.small)
                    // One draft at a time: opening another would drop it.
                    .disabled(editing != nil)
                    .accessibilityLabel("Edit \(entry.title)")
                }
                // No confirmation: the notice offers Undo.
                Button { center.delete(entry) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Delete")
                    .accessibilityLabel("Delete \(entry.title)")
            }
            .disabled(center.busy.contains(entry.id))
        }
    }
}
