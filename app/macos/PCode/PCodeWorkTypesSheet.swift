import SwiftUI

/// Bind the sheet to the originating checkout and conversation, never the current selection.
struct PCodeWorkTarget: Identifiable {
    let id = UUID()
    let project: String
    let title: String
    let paneID: UUID?
    let sessionID: String?

    /// The pane is launched in the project, but its host may have entered a linked checkout.
    /// Never use a previous conversation's directory during a session switch.
    static func checkout(sessionID: String?, host: PCodeHostClientState?, saved: String?) -> String? {
        if let host {
            guard host.sessionID.isEmpty || host.sessionID == sessionID else { return nil }
            if host.sessionID == (sessionID ?? ""), !host.workspace.isEmpty { return host.workspace }
        }
        return saved
    }

    private static func checkout(_ pane: PCodeSessionPane, in workspace: PCodeWorkspace) -> String? {
        checkout(sessionID: pane.sessionID, host: pane.composer.currentState,
                 saved: workspace.info(for: pane)?.workspace)
    }

    init(_ row: PCodeSidebarRow, in workspace: PCodeWorkspace) {
        title = workspace.rowFacts.displayTitle(for: row)
        sessionID = row.sessionID
        let directory: String?
        switch row {
        case .pane(let pane):
            paneID = pane.id
            directory = Self.checkout(pane, in: workspace)
        case .dormant(let info), .recent(let info):
            paneID = nil
            directory = info.workspace
        case .hosted(let hosted):
            paneID = nil
            directory = hosted.info.workspace
        }
        project = directory.flatMap { $0.hasPrefix("/") ? PCodePaths.normalize($0) : nil } ?? ""
    }

    private func matches(_ pane: PCodeSessionPane, in workspace: PCodeWorkspace) -> Bool {
        pane.sessionID == sessionID && Self.checkout(pane, in: workspace).map(PCodePaths.normalize) == project
    }

    func stillInCheckout(in workspace: PCodeWorkspace) -> Bool {
        if let paneID {
            guard let pane = workspace.panes.first(where: { $0.id == paneID }) else { return false }
            return matches(pane, in: workspace)
        }
        guard let sessionID else { return false }
        if let pane = workspace.panes.first(where: { $0.sessionID == sessionID }) {
            return matches(pane, in: workspace)
        }
        return workspace.savedSession(sessionID).map { PCodePaths.normalize($0.workspace) } == project
    }

    /// A resume can open a fork. Don't put work commands in the outbox: the requested
    /// ID and saved path are only hints until the host confirms both in its welcome.
    @MainActor func canSend(to composer: PCodeComposerSession) -> Bool {
        let state = composer.currentState
        return composer.connection == .attached && !composer.isConductor && state.saving &&
            !state.startupPending && state.startupError.isEmpty && composer.pendingPromptAfterReset == nil &&
            state.sessionID == (sessionID ?? "") && !state.workspace.isEmpty &&
            PCodePaths.normalize(state.workspace) == project
    }

    @MainActor func submit(_ command: String, in workspace: PCodeWorkspace) async -> Bool {
        guard !project.isEmpty, PCodeFolderTrust.shared.isTrusted(project) else { return false }
        let pane: PCodeSessionPane?
        if let paneID {
            pane = workspace.panes.first { $0.id == paneID }
        } else if let sessionID {
            pane = workspace.openSessionFromNotification(sessionID: sessionID, allowWorkspaceFallback: false)
        } else { return false }
        guard let pane else { return false }
        let composer = pane.composer
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        func awaitingHost() -> Bool {
            switch composer.connection {
            case .starting, .reconnecting: return true
            case .attached: return composer.currentState.startupPending
            default: return false
            }
        }
        while awaitingHost() {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        guard !Task.isCancelled, workspace.panes.contains(where: { $0 === pane }),
              pane.sessionID == sessionID, canSend(to: composer),
              PCodeFolderTrust.shared.isTrusted(project) else { return false }
        composer.sendSessionCommand(command)
        workspace.select(pane)
        composer.focus()
        return true
    }
}

struct PCodeWorkTypesSheet: View {
    let workspace: PCodeWorkspace
    @ObservedObject private var taskBoard: PCodeTaskBoardStore
    let target: PCodeWorkTarget
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: PCodeWorkCatalog?
    @State private var selection: Page?
    @State private var history: [PCodeWorkCatalog.Revision]?
    @State private var busy = false
    @State private var error: String?
    @State private var prompt = ""
    @State private var sending: String?
    @State private var editing = false
    @State private var draft = PCodeWorkDraft()
    @State private var slug = ""
    @State private var raw: String?
    @State private var restoring: PCodeWorkCatalog.Revision?

    init(workspace: PCodeWorkspace, target: PCodeWorkTarget) {
        self.workspace = workspace
        taskBoard = workspace.resources.taskBoard
        self.target = target
    }

    private enum Page: Hashable {
        case outcomes, type(String), proposal(String), fromSession, describe
    }

    private var outcomes: [PCodeTrackedWorkItem] {
        guard let id = target.sessionID else { return [] }
        return taskBoard.trackedWork(for: id)
    }

    private var current: PCodeWorkCatalog.Definition? {
        guard case .type(let slug) = selection else { return nil }
        return catalog?.types.first { $0.slug == slug }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Work Types").font(.headline)
                    Text(target.project).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if busy || sending != nil { ProgressView().controlSize(.small) }
                Button { reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly).disabled(editing)
                Button(editing ? "Discard Edits" : "Done") {
                    if editing { endEdit() } else { dismiss() }
                }
            }.padding()
            Divider()
            if let catalog {
                HStack(spacing: 0) {
                    sidebar(catalog).frame(width: 210).disabled(editing)
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        if editing {
                            editor
                        } else if selection == .outcomes {
                            Text(target.title).font(.title2).lineLimit(2)
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 10) {
                                    PCodeTrackedWorkList(items: outcomes)
                                }
                            }
                        } else if let current {
                            if let history { revisions(history, for: current) } else { detail(current) }
                        } else if case .proposal(let id) = selection,
                                  let proposal = catalog.proposals.first(where: { $0.id == id }) {
                            review(proposal)
                        } else if selection == .fromSession || selection == .describe {
                            let session = selection == .fromSession
                            Text(session ? "Create from this session" : "Describe a work type").font(.title2)
                            Text(catalog.policy == .auto ? "Ask the agent for reusable instructions. Automatic maintenance can write the project files directly." : "Ask the agent for reusable Markdown instructions. Review proposals here before applying them.")
                            send(session ? .fromSession : .describe,
                                 placeholder: session ? "Focus (optional)" : "What should the agent own?",
                                 label: "Ask for Draft")
                            Spacer()
                        } else {
                            Text("Choose a work type or create a new one.").foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(18)
                }
            } else if !outcomes.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        PCodeTrackedWorkList(items: outcomes)
                    }.padding()
                }
            } else { Spacer() }
            if let error {
                Divider()
                Text(error).foregroundStyle(.red).textSelection(.enabled).lineLimit(4).padding(10)
            }
        }
        .frame(width: 760, height: 540)
        .disabled(busy || sending != nil)
        .interactiveDismissDisabled(editing || busy || sending != nil)
        .onAppear { if catalog == nil { reload() } }
        .task(id: sending) {
            guard let sending else { return }
            if await target.submit(sending, in: workspace) { dismiss() }
            else { error = "Could not send. Reopen the original trusted session in the native composer and try again." }
            self.sending = nil
        }
        .alert("Undo this edit and all later ones?", isPresented: Binding(
            get: { restoring != nil }, set: { if !$0 { restoring = nil } }), presenting: restoring
        ) { revision in
            Button("Undo Edits", role: .destructive) {
                if let current {
                    reload(.restore(slug: current.slug, id: revision.id, version: current.version))
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { revision in Text("Restore the definition and any edited helpers to just before \(revision.created_at). Undoing creation removes the project override.") }
    }

    private func sidebar(_ catalog: PCodeWorkCatalog) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            List(selection: $selection) {
                if !outcomes.isEmpty {
                    Label("Tracked work (\(outcomes.count))", systemImage: "list.bullet.rectangle")
                        .tag(Page.outcomes)
                }
                Section("Work types") {
                    ForEach(catalog.types, id: \.slug) { type in
                        Text(type.name).tag(Page.type(type.slug))
                    }
                }
                if !catalog.proposals.isEmpty {
                    Section("Proposed changes") {
                        ForEach(catalog.proposals) { change in
                            Text(change.slug).tag(Page.proposal(change.id))
                        }
                    }
                }
                Section("Ask for a draft") {
                    Label("From this session", systemImage: "bubble.left").tag(Page.fromSession)
                    Label("From a description", systemImage: "text.bubble").tag(Page.describe)
                }
            }
            .listStyle(.sidebar)
            .onChange(of: selection) { history = nil; prompt = ""; error = nil }
            Button { editing = true; selection = nil } label: {
                Label("New Work Type", systemImage: "plus")
            }.padding(.horizontal)
            Divider()
            Picker("Agent edits", selection: Binding(get: { catalog.policy }, set: { reload(.policy($0)) })) {
                Text("Never").tag(PCodeWorkCatalog.Policy.never)
                Text("Suggest").tag(PCodeWorkCatalog.Policy.suggest)
                Text("Auto-apply").tag(PCodeWorkCatalog.Policy.auto)
            }.padding([.horizontal, .bottom], 12)
        }
    }

    private func detail(_ type: PCodeWorkCatalog.Definition) -> some View {
        Group {
            HStack {
                Text(type.name).font(.title2).lineLimit(1)
                Spacer()
                Button("History") { loadHistory(type.slug) }
                Button("Edit Markdown") { editing = true; raw = type.markdown; slug = type.slug }
            }
            Text("\(type.scope.capitalized) · \(type.slug) · Board \(type.board ? "on" : "off") · Inbox \(type.inbox ? "on" : "off")")
                .foregroundStyle(.secondary).font(.caption)
            if !type.description.isEmpty { Text(type.description).lineLimit(3) }
            document(type.markdown)
            send(.start(type.slug), placeholder: "What should this session do?", label: "Start Work")
        }
    }

    private func send(_ action: PCodeWorkPrompt, placeholder: String, label: String) -> some View {
        let command = action.command(prompt)
        return VStack(alignment: .leading) {
            Text("Send to \(target.title)").lineLimit(1).font(.callout).foregroundStyle(.secondary)
            TextField(placeholder, text: $prompt, axis: .vertical).lineLimit(2...5)
            HStack {
                if let command {
                    Text(command).font(.caption.monospaced()).lineLimit(1).foregroundStyle(.secondary)
                }
                Spacer()
                Button(label) { sending = command }
                    .buttonStyle(.borderedProminent).disabled(command == nil)
            }
        }
    }

    private var editor: some View {
        let key = slug.isEmpty ? draft.suggestedSlug : slug
        let text = raw ?? draft.markdown
        let invalid = !PCodeWorkDraft.validSlug(key) || text.utf8.count > 65536 ||
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            (raw == nil && draft.objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        return Group {
            Text(current == nil ? "New Work Type" : "Edit Work Type").font(.title2)
            if current == nil {
                TextField("Slug (defaults to name)", text: $slug)
            }
            Text(".agents/work-types/\(key)/WORK.md").font(.caption.monospaced()).foregroundStyle(.secondary)
            if raw != nil {
                TextEditor(text: Binding(get: { raw ?? "" }, set: { raw = $0 }))
                    .font(.body.monospaced()).autocorrectionDisabled().accessibilityLabel("WORK.md Markdown")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Name", text: $draft.name)
                        TextField("Objective (required)", text: $draft.objective, axis: .vertical).lineLimit(2...6)
                        TextField("Workflow", text: $draft.workflow, axis: .vertical).lineLimit(2...6)
                        TextField("When to involve me", text: $draft.involve, axis: .vertical).lineLimit(2...6)
                        TextField("Result", text: $draft.result, axis: .vertical).lineLimit(2...6)
                    }
                }
            }
            if text.utf8.count > 65536 { Text("WORK.md must be 64 KiB or less.").foregroundStyle(.red) }
            else if !key.isEmpty && !PCodeWorkDraft.validSlug(key) {
                Text("Use up to 64 lowercase letters or digits separated by single hyphens.").foregroundStyle(.red)
            }
            HStack {
                if raw == nil { Button("Continue in Markdown") { raw = text; slug = key } }
                Spacer()
                Button(current?.scope == "project" ? "Save" : "Save to Project") {
                    reload(.save(slug: key, version: current?.version ?? "", markdown: text), select: key)
                }.buttonStyle(.borderedProminent).disabled(invalid)
            }
        }
    }

    private func document(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }.background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
    }

    private func review(_ proposal: PCodeWorkCatalog.Proposal) -> some View {
        Group {
            Text("Proposal: \(proposal.slug)").font(.title2)
            document(proposal.diff.isEmpty ? proposal.markdown : proposal.diff)
            HStack {
                Spacer()
                Button("Reject") { reload(.reject(proposal.id)) }
                Button("Apply to Project") { reload(.accept(proposal.id), select: proposal.slug) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func revisions(_ entries: [PCodeWorkCatalog.Revision], for type: PCodeWorkCatalog.Definition) -> some View {
        Group {
            HStack {
                Text("History: \(type.name)").font(.headline)
                Spacer()
                Button("Back") { history = nil }
            }
            if entries.isEmpty { Text("No saved revisions.").foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(entries) { revision in
                        HStack {
                            Text(revision.created_at)
                            Spacer()
                            Button("Undo Through Here…") { restoring = revision }
                        }
                        Text(verbatim: revision.diff).font(.body.monospaced()).textSelection(.enabled)
                        Divider()
                    }
                }
            }
        }
    }

    private func endEdit() {
        editing = false
        raw = nil
        slug = ""
        draft = PCodeWorkDraft()
        error = nil
    }

    private func loadHistory(_ slug: String) {
        guard !busy else { return }
        busy = true
        error = nil
        let cli = PCodeWorkCLI(project: target.project)
        Task { @MainActor in
            defer { busy = false }
            do { history = try await Task.detached { try cli.history(slug) }.value }
            catch { self.error = error.localizedDescription }
        }
    }

    private func reload(_ mutation: PCodeWorkCLI.Mutation? = nil, select slug: String? = nil) {
        guard !busy else { return }
        guard !target.project.isEmpty else {
            error = "Waiting for the session’s checkout. Reopen Work Types once it’s ready."
            return
        }
        busy = true
        error = nil
        let cli = PCodeWorkCLI(project: target.project)
        Task { @MainActor in
            defer { busy = false }
            do {
                if let mutation {
                    guard target.stillInCheckout(in: workspace) else {
                        error = "This session changed checkout. Reopen Work Types before making changes."
                        return
                    }
                    try await Task.detached { try cli.apply(mutation) }.value
                    // A successful mutation invalidates the old versions, even if refresh fails.
                    endEdit()
                    catalog = nil
                }
                let updated = try await Task.detached { try cli.catalog() }.value
                history = nil
                catalog = updated
                if let slug { selection = .type(slug) }
                if selection == .outcomes, !outcomes.isEmpty { return }
                if current == nil { selection = updated.types.first.map { .type($0.slug) } ?? .describe }
            } catch { self.error = error.localizedDescription }
        }
    }
}
