import AppKit
import SwiftUI

// The branch in the title bar, with a card to update it, open a pull request or switch to
// another, and the link to the pull request it is in (`dev/session-display.md`, "Changes sit
// with the session's name").

// MARK: - Git

/// A branch the checkout can switch to.
struct GitBranch: Identifiable, Equatable {
    let name: String
    /// Only on `origin`: switching creates a local branch that tracks it.
    var isRemote = false
    /// The other checkout that has it out. Git allows a branch in one at a time.
    var worktree: String?

    var id: String { name }
}

struct BranchSwitchError: LocalizedError {
    let errorDescription: String?
}

extension GitDiffProvider {
    /// The branch and commit checked out in any checkout, as `worktreeCheckout` gives them for
    /// a linked one. Nil where no branch is checked out.
    func branchCheckout(in directory: String) async -> String? {
        guard isExistingDirectory(directory),
              let output = try? await runGit(["rev-parse", "HEAD", "--symbolic-full-name", "HEAD"], in: directory),
              output.status == 0 else { return nil }
        let lines = output.stdoutString.split(separator: "\n")
        guard lines.count == 2, lines[1].hasPrefix("refs/heads/") else { return nil }
        return "\(lines[1]) \(lines[0])"
    }

    /// Local branches, then those only on `origin`, each latest commit first.
    func branches(in directory: String) async -> [GitBranch] {
        guard isExistingDirectory(directory),
              let output = try? await runGit(
                ["for-each-ref", "--sort=-committerdate", "--format=%(refname)%09%(worktreepath)",
                 "refs/heads", "refs/remotes/origin"], in: directory),
              output.status == 0 else { return [] }
        return Self.parseBranches(output.stdoutString)
    }

    static func parseBranches(_ output: String) -> [GitBranch] {
        var local: [GitBranch] = []
        var remote: [GitBranch] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if fields[0].hasPrefix("refs/heads/") {
                let worktree = fields.count > 1 && !fields[1].isEmpty ? fields[1] : nil
                local.append(GitBranch(name: String(fields[0].dropFirst("refs/heads/".count)), worktree: worktree))
            } else if fields[0].hasPrefix("refs/remotes/origin/"), fields[0] != "refs/remotes/origin/HEAD" {
                remote.append(GitBranch(name: String(fields[0].dropFirst("refs/remotes/origin/".count)), isRemote: true))
            }
        }
        let names = Set(local.map(\.name))
        return local + remote.filter { !names.contains($0.name) }
    }

    /// Tracked files with uncommitted changes. Git carries them to the next branch.
    func uncommittedCount(in directory: String) async -> Int {
        guard let output = try? await runGit(["status", "--porcelain", "-uno"], in: directory),
              output.status == 0 else { return 0 }
        return output.stdoutString.split(separator: "\n").count
    }

    /// Never forced: Git refuses rather than lose an edit, and its reason is the error.
    func switchBranch(to branch: GitBranch, in directory: String) async throws {
        let arguments = branch.isRemote
            ? ["switch", "--track", "-c", branch.name, "origin/\(branch.name)"]
            : ["switch", "--no-guess", branch.name]
        let output = try await runGit(arguments, in: directory)
        guard output.status != 0 else { return }
        // A failing post-checkout hook fails the command after the switch is done.
        if GitHead.branch(in: directory) == branch.name { return }
        throw BranchSwitchError(errorDescription: trimmedError(
            String(decoding: output.stderr, as: UTF8.self), fallback: "Git could not switch to \(branch.name)."))
    }
}

// MARK: - Watching

/// The branch out in a checkout no one session owns, and its pull request. Filled in while
/// the title bar shows it.
@MainActor
final class CheckoutWatch: ObservableObject {
    @Published private(set) var branch: String?
    @Published private(set) var pullRequest: BranchPRs.Entry?
    private var checkout: String?

    /// Reading the branch is a couple of small files, so a switch made in a terminal shows
    /// within seconds. GitHub is asked only when an answer is due, and not waited for.
    func follow(project: String, directory: String) async {
        while !Task.isCancelled {
            await look(at: directory)
            if let checkout, NSApp.isActive {
                Task {
                    await BranchPRs.shared.refreshIfDue(
                        project: project, directory: directory, checkout: checkout)
                }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func look(at directory: String) async {
        let latest = await GitDiffProvider().branchCheckout(in: directory)
        let name = await Task.detached(priority: .utility) { GitHead.branch(in: directory) }.value
        guard !Task.isCancelled else { return }
        if name != branch { branch = name }
        let entry = latest.flatMap {
            WorkWatch.shown(
                BranchPRs.shared.entry(for: directory, checkout: $0),
                carrying: pullRequest, from: checkout, to: $0)
        }
        // Never one branch's pull request beside another's name.
        .flatMap { $0.isAbout(name) ? $0 : nil }
        checkout = latest
        if entry != pullRequest { pullRequest = entry }
    }
}

extension Notification.Name {
    /// The app changed which branch, or which commit of it, a checkout has out.
    static let pcodeBranchChanged = Notification.Name("PCodeBranchChanged")
}

/// The checkouts whose branch the app is changing, whichever window or card asked.
@MainActor
private enum BranchChanges {
    static var roots: Set<String> = []
}

extension Workspace {
    /// Look again for sessions at work in terminals, which is otherwise done twice a minute.
    @MainActor fileprivate func refreshSessions() async {
        await withCheckedContinuation { done in reloadHistory { _ in done.resume() } }
    }

    /// The sessions running in the same checkout as `directory`, and whether any is at work.
    @MainActor func sessions(sharing directory: String) -> (ids: Set<String>, isWorking: Bool) {
        guard let root = GitHead.root(of: directory) else { return ([], false) }
        var ids: Set<String> = []
        var isWorking = false
        for pane in panes where GitHead.root(of: pane.workDirectory) == root {
            ids.insert(pane.sessionID ?? pane.id.uuidString)
            if pane.isTurnInFlight || pane.composer.state.jobCount > 0 { isWorking = true }
        }
        // Those with no pane here: other windows, sessions running in the background, and
        // pcode at work in a terminal, which only its session's lock tells of.
        for (id, host) in resources.allHostStatuses {
            // Either can be behind the other after a session moves to another checkout.
            let places = [host.workspace, resources.sessionHistory.historyByID[id]?.workspace ?? ""]
            guard places.contains(where: { !$0.isEmpty && GitHead.root(of: $0) == root }) else { continue }
            ids.insert(id)
            if host.isWorking || host.runningCommands > 0 { isWorking = true }
        }
        for id in resources.sessionHistory.lockedRunningIDs {
            guard let info = resources.sessionHistory.historyByID[id],
                  GitHead.root(of: info.workspace) == root else { continue }
            ids.insert(id)
            isWorking = true
        }
        return (ids, isWorking)
    }
}

// MARK: - Updating

/// The branch against the one its work goes to, from `pcode --branch-update`, which runs with
/// the project's own environment: a fetch can need its credentials.
struct BranchStanding: Decodable, Equatable {
    var branch = ""
    var base = ""
    /// As last fetched.
    var ahead = 0
    var behind = 0
    var dirty = false
    /// The base is on a remote, so a pull request into it is possible.
    var remote = false

    private struct Update: Decodable {
        var message: String?
        var error: String?
        var conflicts: [String]?
    }

    enum Outcome: Equatable {
        case updated(String)
        case failed(String)
        /// Undone already. These files need someone to merge them.
        case conflicts([String])
    }

    static func load(project: String, directory: String, base: String?) async -> Self? {
        decode(await run("status", project: project, directory: directory, base: base))
    }

    /// Why the base could not be fetched, or nil when it was.
    static func fetch(project: String, directory: String, base: String?) async -> String? {
        let reply: Update? = decode(await run("fetch", project: project, directory: directory, base: base))
        return reply == nil ? "Could not fetch the base branch." : reply?.error
    }

    /// Only if `branch` is still the one checked out.
    static func merge(project: String, directory: String, branch: String, base: String?) async -> Outcome {
        outcome(await run("merge", project: project, directory: directory, branch: branch, base: base))
    }

    static func outcome(_ output: String) -> Outcome {
        guard let update: Update = decode(output) else { return .failed("Could not update the branch.") }
        if let files = update.conflicts, !files.isEmpty { return .conflicts(files) }
        if let message = update.message { return .updated(message) }
        return .failed(update.error ?? "Could not update the branch.")
    }

    /// The shell that starts pcode can print lines of its own first.
    static func decode<T: Decodable>(_ output: String) -> T? {
        output.split(separator: "\n").reversed().lazy
            .compactMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) }.first
    }

    private static func run(
        _ action: String, project: String, directory: String, branch: String? = nil, base: String?
    ) async -> String {
        let arguments = ["--branch-update", action, project, directory] + [branch, base].compactMap { $0 }
        // Long, since Git hooks run after a merge: stopping it then would report a failure.
        return await Task.detached(priority: .userInitiated) {
            NativeCommands.runPcode(arguments, directory: project, timeout: 600).output
        }.value
    }
}

/// What the branch list asks the session's agent for.
enum BranchPrompt {
    static func pullRequest(branch: String, base: String) -> String {
        """
        Create a pull request from `\(branch)` into `\(base)`. Commit this session's own changes first if any are \
        uncommitted, push the branch without forcing, and write the title and description from the work, following \
        the repository's pull request template and conventions. Reply with the link.
        """
    }

    static func merge(branch: String, base: String, files: [String]) -> String {
        """
        Bring `\(branch)` up to date: fetch, then merge the latest `\(base)` into it. Don't rebase, and don't push. \
        It conflicts in:
        \(files.map { "- \($0)" }.joined(separator: "\n"))

        Resolve each file so the intent of both sides survives, run the relevant tests, then commit the merge.
        """
    }
}

// MARK: - Drawing

/// The branch's name with a chevron. Clicking it shows what can be done with the branch and,
/// in a checkout no one session owns, the others to switch to.
struct BranchMenuButton: View {
    let name: String
    /// Off in a session's own worktree, which keeps its branch for life.
    let canSwitch: Bool
    let project: String
    let pullRequest: BranchPRs.Entry?
    let pane: SessionPane
    let workspace: Workspace
    @State private var isShown = false
    @State private var hovered = false

    var body: some View {
        Button { isShown.toggle() } label: {
            HStack(spacing: 3) {
                Text(name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .opacity(0.6)
            }
            .foregroundStyle(.secondary.opacity(hovered || isShown ? 1 : 0.72))
            .padding(.horizontal, 5)
            .frame(height: 19)
            .background {
                RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovered || isShown ? 0.08 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("\(name)\n\(canSwitch ? "Switch or update the branch" : "Update the branch")")
        .accessibilityLabel("Branch")
        .accessibilityValue(name)
        .floatingCard(isPresented: $isShown, edge: .below, alignment: .leading) {
            BranchCard(
                name: name, canSwitch: canSwitch, project: project, pullRequest: pullRequest, pane: pane,
                workspace: workspace) { isShown = false }
        }
    }
}

private struct BranchCard: View {
    let name: String
    let canSwitch: Bool
    let project: String
    let pullRequest: BranchPRs.Entry?
    let pane: SessionPane
    let workspace: Workspace
    let close: () -> Void

    private enum Work { case updating, switching }

    @State private var query = ""
    @State private var branches: [GitBranch]?
    @State private var focused = 0
    @State private var hoveredAction: String?
    @State private var standing: BranchStanding?
    /// The pull request's base `standing` was read against. Updating uses that one, so it
    /// merges what the button says.
    @State private var standingBase: String?
    @State private var uncommitted = 0
    @State private var others = 0
    /// Why nothing can be changed now.
    @State private var blocked: String?
    @State private var done: String?
    @State private var error: String?
    @State private var conflicts: [String] = []
    @State private var work: Work?

    private var directory: String { pane.workDirectory }
    private var branch: String { standing?.branch ?? name }
    private var base: String { standing?.base ?? "" }
    /// An open pull request says what the branch is for better than the repository does.
    private var pullRequestBase: String? {
        guard let pr = pullRequest?.pr, pr.state == .open, pr.branch == branch, !pr.base.isEmpty else { return nil }
        return pr.base
    }

    /// Only once GitHub has said there is none: not knowing is not the same.
    private var canCreatePullRequest: Bool {
        guard let pullRequest, pullRequest.hasNone, let standing, pullRequest.isAbout(standing.branch) else { return false }
        return standing.remote && standing.branch != standing.base && (standing.ahead > 0 || standing.dirty)
    }

    private var matches: [GitBranch] {
        let words = query.lowercased().split(separator: " ")
        return (branches ?? []).filter { branch in
            let name = branch.name.lowercased()
            return words.allSatisfy { name.contains($0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let blocked { note(blocked, symbol: "pause.circle") }
            if let done { note(done, symbol: "checkmark.circle", tint: .pcodeSuccess) }
            if let error { note(error, symbol: "exclamationmark.triangle", tint: .pcodeError) }
            actions
            if canSwitch {
                CardDivider()
                switcher
            }
        }
        .padding(FloatingCard.padding)
        .frame(width: 340)
        .task { if canSwitch { await loadBranches() } }
        // Again once the pull request is known to be this branch's.
        .task(id: pullRequestBase) { await loadStanding() }
        .task { await workspace.refreshSessions() }
        .task {
            while !Task.isCancelled {
                check()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: 1) {
            if !conflicts.isEmpty {
                action(
                    "Merge \(base) with Agent", symbol: "sparkles",
                    detail: "\(conflicts.count) conflict\(conflicts.count == 1 ? "" : "s")", enabled: blocked == nil,
                    help: conflicts.joined(separator: "\n")
                ) { ask(BranchPrompt.merge(branch: branch, base: base, files: conflicts)) }
            } else if standing == nil || !base.isEmpty {
                action(
                    base.isEmpty ? "Update from Base" : branch == base ? "Pull Latest" : "Update from \(base)",
                    symbol: "arrow.down.to.line", detail: updateDetail,
                    enabled: blocked == nil && work == nil && standing?.dirty == false && standingBase == pullRequestBase,
                    help: branch == base
                        ? "Fetch and fast-forward \(base)" : "Fetch, then merge \(base) into \(branch)",
                    run: update)
            }
            if canCreatePullRequest {
                action(
                    "Create Pull Request with Agent", symbol: "arrow.triangle.pull", detail: "into \(base)",
                    enabled: blocked == nil && work == nil,
                    help: "The session's agent pushes \(branch) and writes the pull request"
                ) { ask(BranchPrompt.pullRequest(branch: branch, base: base)) }
            }
            action("Copy Branch Name", symbol: "doc.on.doc", detail: nil, enabled: true, help: branch) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch, forType: .string)
                close()
            }
        }
    }

    private var updateDetail: String? {
        if work == .updating { return "Updating…" }
        guard let standing else { return nil }
        if standing.dirty { return "Uncommitted changes" }
        return standing.behind > 0 ? "\(standing.behind) behind" : nil
    }

    private func action(
        _ title: String, symbol: String, detail: String?, enabled: Bool, help: String, run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            CardRow(highlighted: enabled && hoveredAction == title) {
                Image(systemName: symbol).cardFont(.body).foregroundStyle(.secondary).frame(width: 16)
                Text(title).cardFont(.body).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let detail {
                    Text(detail).cardFont(.detail).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { inside in
            if inside { hoveredAction = title } else if hoveredAction == title { hoveredAction = nil }
        }
        .help(help)
    }

    private func ask(_ prompt: String) {
        guard check(), pane.composer.submit(prompt) else { return }
        close()
    }

    private func update() {
        guard work == nil, check() else { return }
        let (project, directory, branch, base) = (project, directory, branch, standingBase)
        // Not tied to the card: closing it must not stop Git halfway.
        change(.updating) {
            if let problem = await BranchStanding.fetch(project: project, directory: directory, base: base) {
                error = problem
                return
            }
            // Again after the network: a turn may have started meanwhile.
            guard await isFree() else {
                error = "A session started working here, so nothing was merged."
                return
            }
            switch await BranchStanding.merge(project: project, directory: directory, branch: branch, base: base) {
            case .updated(let message): done = message
            case .failed(let message): error = message
            case .conflicts(let files):
                conflicts = files
                error = "Merging \(self.base) conflicts, so it was undone:\n" + files.prefix(5).joined(separator: "\n")
                    + (files.count > 5 ? "\nand \(files.count - 5) more" : "")
            }
            workspace.checkoutChanged(directory)
            standing = await BranchStanding.load(project: project, directory: directory, base: base) ?? standing
        }
    }

    /// One change at a time in a checkout, whichever card or window it comes from.
    private func change(_ kind: Work, _ body: @escaping @MainActor () async -> Void) {
        guard let root = GitHead.root(of: directory), BranchChanges.roots.insert(root).inserted else { return }
        work = kind
        (done, error) = (nil, nil)
        Task { @MainActor in
            await body()
            BranchChanges.roots.remove(root)
            work = nil
        }
    }

    // MARK: Switching

    @ViewBuilder private var switcher: some View {
        let matches = matches
        let inWorktrees = (branches ?? []).contains { $0.worktree != nil && $0.name != name }
        PaletteSearchField(
            query: $query, placeholder: "Switch branch",
            move: { focused = min(max(focused + $0, 0), max(matches.count - 1, 0)) },
            submit: { _ in if matches.indices.contains(focused) { pick(matches[focused]) } },
            cancel: close)
            .onChange(of: query) { _, _ in focused = 0 }
        if blocked == nil {
            if uncommitted > 0 {
                note(
                    "\(uncommitted) uncommitted file\(uncommitted == 1 ? "" : "s") will come along to the new branch.",
                    symbol: "pencil.circle", tint: .pcodeAttention)
            }
            if others > 0 {
                note(
                    "\(others) other session\(others == 1 ? " shares" : "s share") this checkout and will switch too.",
                    symbol: "rectangle.stack")
            }
            if inWorktrees {
                note(
                    "Worktrees merge into whichever branch is out here.", symbol: "arrow.triangle.merge")
            }
        }
        if branches != nil, matches.isEmpty {
            Text("No branches found").cardFont(.body).foregroundStyle(.secondary).padding(.horizontal, 4)
        }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { index, branch in
                        row(branch, index: index)
                    }
                }
            }
            .frame(height: min(CGFloat(matches.count) * 27, 300))
            .onChange(of: focused) { _, index in
                if matches.indices.contains(index) { proxy.scrollTo(matches[index].id) }
            }
        }
    }

    private func row(_ branch: GitBranch, index: Int) -> some View {
        let isCurrent = branch.name == name
        let elsewhere = isCurrent ? nil : branch.worktree
        let detail = elsewhere.map { "in " + ($0 as NSString).lastPathComponent } ?? (branch.isRemote ? "origin" : nil)
        return Button { pick(branch) } label: {
            CardRow(highlighted: focused == index, current: isCurrent, showsCheck: true) {
                Text(branch.name).cardFont(.body).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let detail {
                    Text(detail).cardFont(.detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!canPick(branch))
        .onHover { if $0 { focused = index } }
        .help(elsewhere.map { "\(branch.name)\nChecked out in \($0)" } ?? branch.name)
    }

    private func canPick(_ branch: GitBranch) -> Bool {
        blocked == nil && work == nil && branch.name != name && branch.worktree == nil
    }

    private func pick(_ branch: GitBranch) {
        guard check(), canPick(branch) else { return }
        let directory = directory
        change(.switching) {
            guard await isFree() else {
                error = "A session started working here, so the branch stayed."
                return
            }
            do {
                try await GitDiffProvider().switchBranch(to: branch, in: directory)
                workspace.checkoutChanged(directory)
                close()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: Both

    private func note(_ text: String, symbol: String, tint: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .cardFont(.detail)
        .padding(.horizontal, 4)
    }

    private func loadBranches() async {
        let provider = GitDiffProvider()
        let found = await provider.branches(in: directory)
        guard !Task.isCancelled else { return }
        branches = found
        uncommitted = await provider.uncommittedCount(in: directory)
    }

    private func loadStanding() async {
        let base = pullRequestBase
        let found = await BranchStanding.load(project: project, directory: directory, base: base)
        guard !Task.isCancelled else { return }
        standing = found ?? BranchStanding(branch: name)
        standingBase = base
    }

    /// Whether the checkout is free to change under every session in it.
    @discardableResult
    private func check() -> Bool {
        let sharing = workspace.sessions(sharing: directory)
        others = max(0, sharing.ids.count - 1)
        blocked = !FolderTrust.shared.isTrusted(project)
            ? "Trust this project to change its branch: its Git hooks would run."
            : sharing.isWorking ? "A session is working in this checkout. Wait until it is done."
            : work == nil && GitHead.root(of: directory).map(BranchChanges.roots.contains) == true
                ? "This branch is being changed." : nil
        return blocked == nil
    }

    private func isFree() async -> Bool {
        await workspace.refreshSessions()
        return !workspace.sessions(sharing: directory).isWorking
    }
}

extension Workspace {
    /// Every open session in the checkout shows its files and diffs.
    @MainActor fileprivate func checkoutChanged(_ directory: String) {
        let root = GitHead.root(of: directory)
        for pane in panes where GitHead.root(of: pane.workDirectory) == root {
            pane.filesStore.refreshTree()
            Task { await pane.changesStore.refreshGit() }
        }
        NotificationCenter.default.post(name: .pcodeBranchChanged, object: nil)
    }
}

/// Opens the branch's pull request on GitHub.
struct BranchPRLink: View {
    let pr: BranchPR
    let checkedAt: Date?
    /// Off where the changes beside it already say how the pull request is doing.
    let showsStatus: Bool
    @State private var hovered = false

    var body: some View {
        if let url = pr.snapshot.prURL {
            let status = WorkGlance.status(of: pr, checkedAt: checkedAt)
            Button { NSWorkspace.shared.open(url) } label: {
                HStack(spacing: 3) {
                    if showsStatus {
                        Image(systemName: status.symbol).foregroundStyle(status.tone.tint)
                    }
                    Text(verbatim: "#\(pr.number)").underline(hovered)
                    Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold)).opacity(0.7)
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(hovered ? .primary : .secondary)
                .fixedSize()
                .padding(.horizontal, 4)
                .frame(height: 19)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help("Open \(status.text) on GitHub\n\(status.help)")
            .accessibilityLabel("Open pull request \(status.text)")
            .contextMenu {
                Button("Copy Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }
        }
    }
}
