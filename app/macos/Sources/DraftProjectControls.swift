import AppKit
import SwiftUI

/// New sessions lead with where the prompt runs, followed by the model and effort.
struct DraftProjectControls: View {
    let workspace: Workspace
    /// The saved session's project and worktree: an open session is always in the published slice.
    @ObservedObject private var history: HistoryStore
    /// A profile's own folder is named after it.
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession

    init(workspace: Workspace, pane: SessionPane, session: ComposerSession) {
        self.workspace = workspace
        history = workspace.resources.sessionHistory
        self.pane = pane
        self.session = session
    }

    private var checkout: String {
        let branch = pane.sessionContext.branch
        if !branch.isEmpty { return branch }
        return workspace.info(for: pane)?.worktreeName ?? pane.worktreeName ?? ""
    }

    var body: some View {
        HStack(spacing: 0) {
            Button { workspace.openDirectoryPicker() } label: {
                Self.pillLabel(workspace.projectName(for: pane), systemImage: "folder")
            }
            .modifier(ComposerControl())
            .help("\(workspace.projectPath(for: pane))\n" + ShortcutAction.openProject.help("Choose project"))
            .layoutPriority(1)
            // Compared models share the checkout they read, so there is none to choose.
            if session.isUnusedDraft, session.repository != .ready, !session.isComparing {
                ProjectRepositoryMenu(session: session)
            } else if session.canChooseWorktree, !session.isComparing {
                Menu {
                    Picker("Checkout", selection: $session.worktreeChoice) {
                        Text("Project Default").tag(ComposerSession.WorktreeChoice.automatic)
                        Text("New Worktree").tag(ComposerSession.WorktreeChoice.new)
                        Text("Main Checkout").tag(ComposerSession.WorktreeChoice.main)
                    }
                    .pickerStyle(.inline)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Self.pillLabel(choiceLabel, systemImage: "arrow.triangle.branch")
                        Self.pillLabel(nil, systemImage: "arrow.triangle.branch")
                    }
                }
                .pcodeTitleBarLabelMenuStyle()
                .modifier(ComposerControl())
                .accessibilityLabel("Checkout")
                .accessibilityValue(choiceLabel)
                .help(choiceLabel + (checkout.isEmpty ? "" : "\nLast reported branch: \(checkout)"))
            } else if !checkout.isEmpty {
                Label(checkout, systemImage: "arrow.triangle.branch")
                    .help(workspace.info(for: pane)?.workspace ?? pane.directory)
            }
            CompareModelsControl(session: session)
            OutsideSessionsOffer(
                project: workspace.projectPath(for: pane),
                isKnownProject: history.hasSessions(in: workspace.projectPath(for: pane)),
                session: session)
        }
        .font(.system(size: 12, weight: .medium))
        .controlSize(.small)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .onAppear { session.refreshRepository() }
        // Nothing is looked up while the host is still starting.
        .onChange(of: session.isUnusedDraft) { unused in if unused { session.refreshRepository() } }
        // The first commit may have been made in a terminal meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            session.refreshRepository()
        }
    }

    /// The look both pickers share: icon, medium-weight title and a down chevron.
    static func pillLabel(_ title: String?, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            if let title { Text(title).frame(minWidth: 28) }
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.5)
        }
        .padding(.horizontal, 8).padding(.vertical, 3.5)
        .contentShape(Capsule())
    }

    private var choiceLabel: String {
        // The last host's branch can outlive a checkout change while its replacement starts.
        switch session.worktreeChoice {
        case .automatic: return "Project Default"
        case .new: return "New Worktree"
        case .main: return "Main Checkout"
        }
    }
}

extension ComposerSession {
    /// Whether this draft would take a worktree if offered one: it can have one, and nobody
    /// has chosen where it runs.
    var isOpenToWorktree: Bool {
        canChooseWorktree && repository == .ready && !isComparing && worktreeChoice == .automatic
            && !declinedWorktree
    }
}

/// In place of the checkout choice while the project's git has nothing to branch from.
struct ProjectRepositoryMenu: View {
    @ObservedObject var session: ComposerSession
    @State private var isSettingUp = false

    private var title: String {
        if isSettingUp { return "Setting up git…" }
        return session.repository == .notGit ? "No git" : "No commits yet"
    }

    var body: some View {
        Menu {
            Section(session.repository.explanation) {
                if let action = session.repository.setupTitle {
                    Button(action) { setUp() }
                }
            }
        } label: {
            // Always spelled out: the icon alone looks like the usual checkout choice.
            DraftProjectControls.pillLabel(title, systemImage: "arrow.triangle.branch").fixedSize()
        }
        .pcodeTitleBarLabelMenuStyle()
        .modifier(ComposerControl())
        .disabled(isSettingUp)
        .accessibilityLabel("Checkout")
        .accessibilityValue(title)
        .help(session.repository.explanation)
    }

    private func setUp() {
        isSettingUp = true
        ProjectSetup.run(session.directory) { [weak session] result in
            isSettingUp = false
            switch result {
            case .success(let note):
                if !note.isEmpty { session?.showToast(note, seconds: 8) }
                session?.refreshRepository()
            case .failure(let error):
                session?.showToast(error.message, seconds: 8)
            }
        }
    }
}
