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

    private enum Work: Equatable { case updating, switching(String) }

    @Environment(\.pcodeCardStyle) private var cardStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlightNamespace

    @State private var query = ""
    @State private var branches: [GitBranch]?
    @State private var focused: Int?
    @State private var listHeight: CGFloat?
    @State private var hoveredRow: Int?
    @State private var pointer = CardPointer()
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
    private var branch: String { standing?.branch.isEmpty == false ? standing!.branch : name }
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
            CardHeader(icon: "arrow.triangle.branch", title: branch) {
                if !canSwitch { CardBadge(text: "Worktree") }
            }
            .truncationMode(.middle)
            .help(branch)
            CardDivider()
            if let blocked { callout(blocked, symbol: "pause.circle") }
            if let done { callout(done, symbol: "checkmark.circle.fill", tint: .pcodeSuccess) }
            if let error {
                callout(
                    error, symbol: "exclamationmark.triangle.fill", tint: .pcodeError,
                    files: conflicts.isEmpty ? [] : conflicts)
            }
            actions
            if canSwitch {
                CardDivider()
                switcher
            }
        }
        .padding(FloatingCard.padding)
        .frame(width: 324)
        .onAppear { pointer.reset(to: NSEvent.mouseLocation) }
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
                    badge: ("\(conflicts.count) conflict\(conflicts.count == 1 ? "" : "s")", .pcodeError),
                    enabled: blocked == nil,
                    help: conflicts.joined(separator: "\n")
                ) { ask(BranchPrompt.merge(branch: branch, base: base, files: conflicts)) }
            } else if standing == nil || !base.isEmpty {
                action(
                    base.isEmpty ? "Update from Base" : branch == base ? "Pull Latest" : "Update from \(base)",
                    symbol: "arrow.down.to.line",
                    detail: updateDetail,
                    badge: updateBadge,
                    busy: work == .updating,
                    enabled: blocked == nil && work == nil && standing?.dirty == false && standingBase == pullRequestBase,
                    help: branch == base
                        ? "Fetch and fast-forward \(base)" : "Fetch, then merge \(base) into \(branch)",
                    run: update)
            }
            if canCreatePullRequest {
                action(
                    "Create Pull Request with Agent", symbol: GitHubSymbol.pullRequest, detail: "into \(base)",
                    enabled: blocked == nil && work == nil,
                    help: "The session's agent pushes \(branch) and writes the pull request"
                ) { ask(BranchPrompt.pullRequest(branch: branch, base: base)) }
            }
            action("Copy Branch Name", symbol: "doc.on.doc", enabled: true, help: branch) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch, forType: .string)
                close()
            }
        }
    }

    private var updateDetail: String? {
        if work == .updating { return "Updating…" }
        guard let standing else { return nil }
        return standing.dirty ? "Uncommitted changes" : nil
    }

    private var updateBadge: (String, Color?)? {
        guard work != .updating, let standing, !standing.dirty, standing.behind > 0 else { return nil }
        return ("\(standing.behind) behind", nil)
    }

    private func action(
        _ title: String, symbol: String, detail: String? = nil, badge: (String, Color?)? = nil,
        busy: Bool = false, enabled: Bool, help: String, run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            CardRow(highlighted: enabled && hoveredAction == title) {
                Group {
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(symbol: symbol).cardFont(.body).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 14, alignment: .center)
                Text(title).cardFont(.body).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let badge {
                    CardBadge(text: badge.0, tint: badge.1)
                } else if let detail {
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
                error = "Merging \(self.base) conflicts, so it was undone:"
            }
            workspace.checkoutChanged(directory)
            standing = await BranchStanding.load(project: project, directory: directory, base: base) ?? standing
        }
    }

    /// One change at a time in a checkout, whichever card or window it comes from.
    private func change(_ kind: Work, _ body: @escaping @MainActor () async -> Void) {
        guard let root = GitHead.root(of: directory), BranchChanges.roots.insert(root).inserted else { return }
        work = kind
        (done, error, conflicts) = (nil, nil, [])
        Task { @MainActor in
            await body()
            BranchChanges.roots.remove(root)
            work = nil
        }
    }

    // MARK: Switching

    @ViewBuilder private var switcher: some View {
        let matches = matches
        BranchSearchField(
            query: $query, placeholder: "Switch branch",
            move: { step in
                let current = self.matches
                let pickable = current.map(canPick)
                hoveredRow = nil
                focused = BranchCardSelection.nextFocusable(from: focused, step: step, pickable: pickable)
            },
            submit: {
                let current = self.matches
                let pickable = current.map(canPick)
                let target = focused ?? (query.isEmpty ? nil : pickable.firstIndex(of: true))
                if let target, current.indices.contains(target), pickable[target] { pick(current[target]) }
            },
            cancel: close)
            .onChange(of: query) { _, next in
                let latest = self.matches
                hoveredRow = nil
                if latest.isEmpty { listHeight = nil }
                focused = next.isEmpty ? nil : latest.indices.first { canPick(latest[$0]) }
            }
        if blocked == nil {
            if uncommitted > 0 {
                callout(
                    "\(uncommitted) uncommitted file\(uncommitted == 1 ? "" : "s") will come along to the new branch.",
                    symbol: "pencil.circle.fill", tint: .pcodeAttention)
            }
            if others > 0 {
                callout(
                    "\(others) other session\(others == 1 ? " shares" : "s share") this checkout and will switch too.",
                    symbol: "rectangle.stack")
            }
        }
        if branches != nil, matches.isEmpty {
            Text("No branches found")
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        } else if !matches.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, branch in
                            row(branch, index: index)
                        }
                    }
                    .animation(Motion.selectionGlide(reduceMotion: reduceMotion), value: focused)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        let capped = min(height, 240)
                        if capped > 0, capped != listHeight { listHeight = capped }
                    }
                }
                .frame(height: min(240, listHeight ?? CGFloat(matches.count) * 28))
                .onChange(of: focused) { _, index in
                    guard let index, index != hoveredRow, matches.indices.contains(index) else { return }
                    let branch = matches[index]
                    proxy.scrollTo(branch.id)
                    CardAccessibility.announceHighlight(
                        CardAccessibility.label(branch.name, branch.isRemote ? "origin" : ""))
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ branch: GitBranch, index: Int) -> some View {
        let isCurrent = branch.name == name
        let elsewhere = isCurrent ? nil : branch.worktree
        let pickable = canPick(branch)
        let isSwitching = work == .switching(branch.name)
        let content = CardRow(
            highlighted: pickable && focused == index, current: isCurrent, showsCheck: true,
            namespace: highlightNamespace
        ) {
            Text(branch.name)
                .cardFont(.body, weight: isCurrent ? .medium : .regular)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if isSwitching {
                ProgressView().controlSize(.mini)
            } else if let elsewhere {
                Text("in " + (elsewhere as NSString).lastPathComponent)
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if branch.isRemote {
                CardBadge(text: "origin")
            }
        }
        if isCurrent {
            // Current stays crisp and non-interactive rather than a disabled or no-op button.
            content
                .help("\(branch.name)\nCurrent branch")
        } else {
            Button { pick(branch) } label: { content }
                .buttonStyle(.plain)
                .disabled(!pickable)
                .onContinuousHover { phase in
                    switch phase {
                    case .active:
                        guard pickable, pointer.moved(to: NSEvent.mouseLocation), focused != index else { return }
                        hoveredRow = index
                        focused = index
                    case .ended:
                        if hoveredRow == index {
                            hoveredRow = nil
                            if focused == index {
                                let latest = self.matches
                                focused = query.isEmpty ? nil : latest.indices.first { canPick(latest[$0]) }
                            }
                        }
                    }
                }
                .help(elsewhere.map { "\(branch.name)\nChecked out in \($0)" } ?? branch.name)
        }
    }

    private func canPick(_ branch: GitBranch) -> Bool {
        blocked == nil && work == nil && branch.name != name && branch.worktree == nil
    }

    private func pick(_ branch: GitBranch) {
        guard check(), canPick(branch) else { return }
        let directory = directory
        change(.switching(branch.name)) {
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

    private func callout(
        _ text: String, symbol: String, tint: Color? = nil, files: [String] = []
    ) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: symbol)
                .cardFont(.detail, weight: .medium)
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                .frame(width: 14, alignment: .center)
                .padding(.top, 1.5)
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                    .cardFont(.detail)
                    .foregroundStyle(tint == nil ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                if !files.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(files.prefix(5)), id: \.self) { file in
                            Text(file)
                                .cardFont(.mono)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if files.count > 5 {
                            Text("and \(files.count - 5) more")
                                .cardFont(.detail)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                .fill(tint?.opacity(0.11) ?? cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
    }

    private func loadBranches() async {
        let provider = GitDiffProvider()
        let found = await provider.branches(in: directory)
        guard !Task.isCancelled else { return }
        branches = found
        if !query.isEmpty, focused == nil {
            let latest = self.matches
            focused = latest.indices.first { canPick(latest[$0]) }
        }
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
        if blocked != nil {
            hoveredRow = nil
            if focused != nil { focused = nil }
        }
        return blocked == nil
    }

    private func isFree() async -> Bool {
        await workspace.refreshSessions()
        return !workspace.sessions(sharing: directory).isWorking
    }
}

/// Keyboard stepping across the branch list: skips the current branch and any out in a worktree.
enum BranchCardSelection {
    static func nextFocusable(from current: Int?, step: Int, pickable: [Bool]) -> Int? {
        let indices = pickable.indices.filter { pickable[$0] }
        guard !indices.isEmpty else { return nil }
        guard let current else { return step >= 0 ? indices.first : indices.last }
        if step > 0 { return indices.first { $0 > current } ?? indices.last }
        if step < 0 { return indices.last { $0 < current } ?? indices.first }
        return pickable.indices.contains(current) && pickable[current] ? current : indices.first
    }
}

/// The card's search line, matching `NativePickerView`: a borderless AppKit field in the card's
/// own body font and quiet field fill, routing arrows, Return and Esc to the list.
private struct BranchSearchField: View {
    @Binding var query: String
    let placeholder: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void
    @Environment(\.pcodeCardStyle) private var cardStyle

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .cardFont(.detail, weight: .medium)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text(placeholder)
                        .cardFont(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                BranchQueryField(query: $query, placeholder: placeholder, move: move, submit: submit, cancel: cancel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .cardFont(.detail)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
    }
}

private final class BranchTextField: NSTextField {
    var caretColor: NSColor = .labelColor {
        didSet { (currentEditor() as? NSTextView)?.insertionPointColor = caretColor }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
            (self.currentEditor() as? NSTextView)?.insertionPointColor = self.caretColor
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { (currentEditor() as? NSTextView)?.insertionPointColor = caretColor }
        return accepted
    }
}

private struct BranchQueryField: NSViewRepresentable {
    @Binding var query: String
    let placeholder: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> BranchTextField {
        let field = BranchTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.setAccessibilityPlaceholderValue(placeholder)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        style(field, context.environment.pcodeCardStyle)
        return field
    }

    func updateNSView(_ field: BranchTextField, context: Context) {
        context.coordinator.parent = self
        style(field, context.environment.pcodeCardStyle)
        if field.stringValue != query { field.stringValue = query }
    }

    private func style(_ field: BranchTextField, _ style: CardStyle?) {
        let font = (style?.fonts ?? .current).nsFont(.body)
        let color = style?.palette.foreground.nsColor ?? .labelColor
        if field.font != font { field.font = font }
        if field.textColor != color { field.textColor = color }
        if field.caretColor != color { field.caretColor = color }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: BranchQueryField

        init(_ parent: BranchQueryField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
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
                        Image(symbol: status.symbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(status.tone.tint)
                    }
                    Text(verbatim: "#\(pr.number)").underline(hovered)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .semibold))
                        .opacity(hovered ? 0.9 : 0.65)
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(hovered ? .primary : .secondary)
                .fixedSize()
                .padding(.horizontal, 5)
                .frame(height: 19)
                .background {
                    RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.08 : 0))
                }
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
