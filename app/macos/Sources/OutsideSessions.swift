import SwiftUI

/// A session saved by another coding tool in this project, as `pcode import --json` lists it.
struct OutsideSession: Decodable, Equatable {
    /// `tool:id`, what `pcode import` takes.
    let ref: String
    /// The tool's name, "Claude Code".
    let label: String
    let title: String
    let branch: String
    /// Seconds since 1970.
    let updated: TimeInterval
    /// The pcode session it was already copied to, or "".
    let imported: String
}

/// Sessions made in Claude Code, Antigravity, Grok Build and Codex, copied into pcode
/// (`src/pcode/outside`). pcode's CLI does the reading; the originals are never changed.
enum OutsideSessions {
    struct Failure: Error, Equatable {
        let message: String
    }

    struct Listing: Decodable, Equatable {
        let sessions: [OutsideSession]
        /// Tools that are installed but did not answer.
        let unreachable: [String]
    }

    private struct Problem: Decodable { let error: String }
    private struct Imported: Decodable { let id: String }
    private struct Offer: Decodable { let offer: String }

    /// The answer is the last line: a login shell may print above it.
    static func answer<Answer: Decodable>(
        _ type: Answer.Type, status: Int32, output: String
    ) -> Result<Answer, Failure> {
        let last = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let data = Data(last.utf8)
        if status == 0, let answer = try? JSONDecoder().decode(type, from: data) { return .success(answer) }
        let problem = (try? JSONDecoder().decode(Problem.self, from: data))?.error
        return .failure(Failure(message: problem ?? "Could not read your other tools' sessions."))
    }

    private static func run<Answer: Decodable>(
        _ arguments: [String], project: String, as type: Answer.Type,
        completion: @escaping (Result<Answer, Failure>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            // A long Antigravity or Grok session takes a while to replay.
            let result = NativeCommands.runPcode(
                ["import", "--json", "-C", project] + arguments, directory: project, timeout: 150)
            let answer = answer(type, status: result.status, output: result.output)
            DispatchQueue.main.async { completion(answer) }
        }
    }

    static func list(project: String, completion: @escaping (Result<Listing, Failure>) -> Void) {
        run([], project: project, as: Listing.self, completion: completion)
    }

    /// Copy one; succeeds with the new pcode session's ID.
    static func copy(
        _ ref: String, project: String, model: String, completion: @escaping (Result<String, Failure>) -> Void
    ) {
        run([ref] + (model.isEmpty ? [] : ["-m", model]), project: project, as: Imported.self) {
            completion($0.map(\.id))
        }
    }

    /// "3 recent Claude Code sessions" in a project pcode has no sessions in, else "".
    static func offer(project: String, completion: @escaping (String) -> Void) {
        run(["--offer"], project: project, as: Offer.self) { result in
            completion((try? result.get())?.offer ?? "")
        }
    }

    static func pickList(_ listing: Listing, now: Date = Date()) -> [String: Any] {
        let silent = listing.unreachable.joined(separator: " and ")
        let ages = RelativeDateTimeFormatter()
        ages.unitsStyle = .short
        let items = listing.sessions.map { session in
            let age = session.updated > 0
                ? ages.localizedString(for: Date(timeIntervalSince1970: session.updated), relativeTo: now) : ""
            return NativeCommands.pickItem(
                id: session.ref, label: session.title,
                detail: [session.label, age, session.branch].filter { !$0.isEmpty }.joined(separator: " · "),
                marker: session.imported.isEmpty ? "" : "imported",
                search: [session.title, "\(session.label) \(session.branch)"])
        }
        return NativeCommands.pickList(
            title: "Import a session",
            header: "Copies it into pcode. The original is not changed."
                + (silent.isEmpty ? "" : " \(silent) did not answer."),
            items: items, enterLabel: "Import")
    }
}

extension NativeCommands {
    /// `/import`: pick another tool's session, copy it, and show the copy.
    static func importSession(context: Context) {
        let open: (String) -> Void = { context.perform(.openImported($0)) }
        context.toast("Looking for sessions in your other tools…")
        OutsideSessions.list(project: context.workspace) { result in
            switch result {
            case .failure(let failure):
                context.toast(failure.message)
            case .success(let listing):
                guard !listing.sessions.isEmpty else {
                    return context.toast("No sessions from Claude Code, Antigravity, Grok Build or Codex in this project.")
                }
                let picker = TerminalPicker()
                picker.showLocal(OutsideSessions.pickList(listing)) { ref, _ in
                    guard let session = listing.sessions.first(where: { $0.ref == ref }) else { return }
                    guard session.imported.isEmpty else { return open(session.imported) }
                    context.toast("Copying from \(session.label)…")
                    OutsideSessions.copy(
                        session.ref, project: context.workspace, model: context.state().model
                    ) { copied in
                        switch copied {
                        case .success(let id): open(id)
                        case .failure(let failure): context.toast(failure.message)
                        }
                    }
                }
                context.present(.picker(title: "Import a session", picker))
            }
        }
    }

    /// `/open-in-claude`: the host forks the conversation, and a terminal tab opens the fork.
    static func openInClaude(context: Context) {
        context.request("query", ["open_in_claude"]) { result, error in
            guard let answer = result as? [String: Any],
                  let command = answer["command"] as? String,
                  let directory = answer["directory"] as? String
            else { return context.toast(error ?? "Could not open this conversation in Claude Code.") }
            context.perform(.runInTerminal(command: command, directory: directory))
        }
    }
}

extension Workspace {
    /// Show a session pcode saved a moment ago, which the history may not list yet.
    func openImportedSession(_ id: String) {
        guard resources.sessionHistory.historyByID[id] == nil else {
            openSessionByID(id)
            return
        }
        reloadHistory { [weak self] _ in self?.openSessionByID(id) }
    }
}

extension HistoryStore {
    /// Whether pcode has sessions of its own in `project`, or cannot tell yet.
    func hasSessions(in project: String) -> Bool {
        !hasLoaded || (allHistory + archivedHistory).contains { $0.normalizedProjectPath == project }
    }
}

/// In a new session of a project pcode has not been used in: the sessions other tools
/// left here, one click from the list `/import` shows.
struct OutsideSessionsOffer: View {
    let project: String
    /// Whether pcode has saved sessions here, so there is nothing to look for.
    let isKnownProject: Bool
    @ObservedObject var session: ComposerSession
    @State private var found = ""

    var body: some View {
        // A view that is always there, so the look runs while there is nothing to show.
        ZStack {
            if session.isUnusedDraft, !isKnownProject, !found.isEmpty {
                Button {
                    HostRequests.runTerminalCommand("/import", session: session, client: nil)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        label(found)
                        label(nil)
                    }
                }
                .modifier(ComposerControl())
                .help("Found \(found) here. Copy one into pcode and continue it.")
                .accessibilityLabel("Import \(found)")
            }
        }
        .task(id: isKnownProject ? "" : project) {
            found = ""
            guard session.isUnusedDraft, !isKnownProject else { return }
            let answer = await withCheckedContinuation { done in
                OutsideSessions.offer(project: project) { done.resume(returning: $0) }
            }
            if !Task.isCancelled { found = answer }
        }
    }

    private func label(_ title: String?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "square.and.arrow.down")
            if let title { Text(title) }
        }
        .padding(.horizontal, 8).padding(.vertical, 3.5)
        .contentShape(Capsule())
    }
}
