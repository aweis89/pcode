import Foundation

/// A session saved by another coding tool in this project, as `pcode import --json` lists it.
struct OutsideSession: Decodable, Equatable, Identifiable {
    /// `tool:id`, what `pcode import` takes.
    let ref: String
    var id: String { ref }
    /// The tool's name, "Claude Code".
    let label: String
    let title: String
    let branch: String
    /// Seconds since 1970.
    let updated: TimeInterval
    /// The pcode session it was already copied to, or "".
    let imported: String

    /// `claude`, which `ProviderLogo` knows the logo of.
    var tool: String { String(ref.prefix { $0 != ":" }) }
    /// "5m", or nil when the tool does not say.
    func age(now: Date = Date()) -> String? {
        updated > 0 ? TimeFormat.relative(Date(timeIntervalSince1970: updated), now: now) : nil
    }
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

    /// Claude Code and Codex answer in about a second; the others' CLIs have to start, so
    /// `quick` leaves them out.
    static func list(
        project: String, quick: Bool = false, completion: @escaping (Result<Listing, Failure>) -> Void
    ) {
        run(quick ? ["--files-only"] : [], project: project, as: Listing.self, completion: completion)
    }

    /// Copy one; succeeds with the new pcode session's ID.
    static func copy(
        _ ref: String, project: String, model: String, completion: @escaping (Result<String, Failure>) -> Void
    ) {
        run([ref] + (model.isEmpty ? [] : ["-m", model]), project: project, as: Imported.self) {
            completion($0.map(\.id))
        }
    }

    /// The pcode session for one: the copy made earlier, or a new one.
    static func open(
        _ session: OutsideSession, project: String, model: String,
        completion: @escaping (Result<String, Failure>) -> Void
    ) {
        guard session.imported.isEmpty else { return completion(.success(session.imported)) }
        copy(session.ref, project: project, model: model, completion: completion)
    }

    /// Recent sessions to offer in a project pcode has none in, newest first.
    static func recent(project: String) async -> [OutsideSession] {
        await withCheckedContinuation { done in
            run(["--offer"], project: project, as: Listing.self) { result in
                done.resume(returning: (try? result.get())?.sessions ?? [])
            }
        }
    }

    static let pickerTitle = "Import a session"

    /// The picker's list. `isComplete` is false while the slower tools are still being asked.
    static func pickList(
        _ listing: Listing, isComplete: Bool = true, query: String = "", selected: String? = nil,
        now: Date = Date()
    ) -> [String: Any] {
        let silent = listing.unreachable.joined(separator: " and ")
        let items = listing.sessions.map { session in
            NativeCommands.pickItem(
                id: session.ref, label: session.title,
                detail: [session.label, session.age(now: now) ?? "", session.branch]
                    .filter { !$0.isEmpty }.joined(separator: " · "),
                marker: session.imported.isEmpty ? "" : "imported",
                search: [session.title, "\(session.label) \(session.branch)"])
        }
        let header = !isComplete ? "Looking in your other tools…"
            : "Copies it into pcode. The original is not changed."
                + (silent.isEmpty ? "" : " \(silent) did not answer.")
        var list = NativeCommands.pickList(
            title: pickerTitle, header: header,
            empty: !isComplete ? "Looking for sessions…"
                : listing.sessions.isEmpty ? "No sessions from your other tools in this project." : "No matches.",
            selected: selected, items: items, enterLabel: "Import")
        list["query"] = query
        return list
    }

    /// A row led by its tool's logo.
    static func rowText(_ row: TerminalPicker.Row) -> NativePickerView.RowText {
        .init(title: row.label, subtitle: row.detail, provider: String(row.id.prefix { $0 != ":" }))
    }
}

extension NativeCommands {
    /// `/import`: pick another tool's session, copy it, and show the copy.
    ///
    /// The list opens at once and fills in as the tools answer, the quick ones first.
    static func importSession(context: Context) {
        let picker = TerminalPicker()
        var sessions: [OutsideSession] = []
        var isComplete = false
        let pick: (String?, String?) -> Void = { ref, _ in
            guard let session = sessions.first(where: { $0.ref == ref }) else { return }
            context.toast("Copying from \(session.label)…")
            OutsideSessions.open(session, project: context.workspace, model: context.state().model) { result in
                switch result {
                case .success(let id): context.perform(.openImported(id))
                case .failure(let failure): context.toast(failure.message)
                }
            }
        }
        // What was typed and selected meanwhile stays as rows arrive.
        let show: (OutsideSessions.Listing) -> Void = { listing in
            sessions = listing.sessions
            let selected = picker.rows.indices.contains(picker.selected) ? picker.rows[picker.selected].id : nil
            picker.showLocal(
                OutsideSessions.pickList(
                    listing, isComplete: isComplete, query: picker.query, selected: selected),
                onPick: pick)
        }
        show(.init(sessions: [], unreachable: []))
        context.present(.picker(title: OutsideSessions.pickerTitle, picker))
        OutsideSessions.list(project: context.workspace, quick: true) { result in
            guard !picker.isStopped, !isComplete, let listing = try? result.get() else { return }
            show(listing)
        }
        OutsideSessions.list(project: context.workspace) { result in
            guard !picker.isStopped else { return }
            isComplete = true
            switch result {
            case .success(let listing): show(listing)
            case .failure(let failure):
                show(.init(sessions: sessions, unreachable: []))
                context.toast(failure.message)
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
