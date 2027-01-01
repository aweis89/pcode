import Foundation

/// A session, as `pcode mobile` lists it (`src/pcode/mobile_sessions.py`).
struct Session: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let project: String
    let model: String
    let state: String
    let unseen: Bool
    let updated: Double
    /// Its running host, the name it was opened by if it was new then. Empty when stopped.
    var host: String?
    /// `needs`, `unread`, `running` or `read`. Nil from a pcode that lists running ones only.
    var group: String?
    /// Changes with each turn, so it says which one this phone has seen.
    var mark: String?
    /// Whether this session is pinned. Nil from an older pcode that doesn't sync pins.
    var pinned: Bool? = nil
    /// Whether it is done, for To Do. Nil while a turn runs or waits on the user, when that
    /// can't be decided, and from an older pcode.
    var done: Bool? = nil
    /// When it was marked done, or last used if it is done by itself. Nil while it isn't done,
    /// and from an older pcode.
    var doneAt: Double? = nil
    /// Done by itself, as it went unused for the days chosen on the Mac.
    var quiet: Bool? = nil
    /// Why one still to do may need the user, such as changes that aren't merged.
    var held: String? = nil
    /// The session this one was forked from, when it is a fork.
    var forkedFrom: String? = nil
    /// What a running session is doing: `active`, `quiet` (nothing new for a while) or
    /// `command` (its turn is over, a command it started is not). Nil when it isn't
    /// running, and from an older pcode.
    var activity: String? = nil
    /// The branch it changed files on, when that isn't the one the work goes to.
    var branch: String? = nil
    /// Its project's folder, the same as `Project.path`. Nil from an older pcode.
    var projectPath: String? = nil
    /// An open `ask_user` question waiting on the user, if any. Nil from an older pcode.
    var question: PendingQuestion? = nil
    /// The IDs of the Mac's Spaces its project is in. Nil until that is known, and from an
    /// older pcode.
    var spaces: [String]? = nil

    private enum CodingKeys: String, CodingKey {
        case id, title, project, model, state, unseen, updated, host, group, mark, pinned, done, quiet, held
        case activity, branch, question, spaces
        case doneAt = "done_at"
        case forkedFrom = "forked_from"
        case projectPath = "project_path"
    }

    func isNamed(_ name: String) -> Bool { id == name || host == name }
    /// Whether the Mac has saved nothing of it yet, so that its title and project are only made up.
    var isUnsaved: Bool { mark == "0:new" }
    var isFork: Bool { forkedFrom?.isEmpty == false }
    var updatedAt: Date { Date(timeIntervalSince1970: updated) }
}

/// How the list is grouped, as in the Mac's Sidebar View menu.
enum SidebarView: String, CaseIterable, Identifiable {
    /// What is left to do, above the sessions marked done.
    case todo
    /// By what is unread, above the sessions already read.
    case status

    var id: Self { self }
    var title: String { self == .todo ? "To Do" : "Status" }
}

/// What a session is listed by, in the order they are shown. To Do has `todo` and `done`
/// where Status has `unread` and `read`.
enum SessionGroup: String, CaseIterable, Identifiable {
    case pinned, needs, todo, unread, running, read, done

    var id: Self { self }

    var title: String {
        switch self {
        case .pinned: "Pinned"
        case .needs: "Needs You"
        case .todo: "To Do"
        case .unread: "Unread"
        case .running: "Running"
        case .read: "Read"
        case .done: "Done"
        }
    }
}

/// One non-empty group of sessions in `SessionListView`.
struct SessionSection: Identifiable, Equatable {
    let group: SessionGroup
    let sessions: [Session]

    var id: SessionGroup { group }

    /// Sessions keep the order they came in, but for Done, which has the last one done first.
    static func sections(
        from sessions: [Session], matching search: String = "", group: (Session) -> SessionGroup,
        doneAt: (Session) -> Double = { $0.doneAt ?? $0.updated }
    ) -> [SessionSection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? sessions : sessions.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.project.localizedCaseInsensitiveContains(query)
        }
        let grouped = Dictionary(grouping: matches, by: group)
        return SessionGroup.allCases.compactMap { kind in
            guard var items = grouped[kind], !items.isEmpty else { return nil }
            if kind == .done {
                let dated = items.enumerated().map { (offset: $0.offset, date: doneAt($0.element)) }
                let order = dated.sorted { $0.date == $1.date ? $0.offset < $1.offset : $0.date > $1.date }
                items = order.map { items[$0.offset] }
            }
            return SessionSection(group: kind, sessions: items)
        }
    }
}

/// A folder on the Mac where a session can start.
struct Project: Decodable, Identifiable, Hashable {
    let path: String
    let name: String
    /// The IDs of the Mac's Spaces it is in. Nil from an older pcode.
    var spaces: [String]? = nil

    var id: String { path }
}

/// What a session can run on: a model, `auto` or `team:NAME`.
struct Model: Decodable, Identifiable, Hashable {
    let id: String
    /// What Auto or a team stands for.
    let detail: String
    /// Whether it takes an effort.
    let effort: Bool
}

/// One row of a conversation. A row sent again with the same `id` replaces the first.
struct Row: Decodable, Identifiable, Equatable {
    let id: String
    /// `prompt`, `answer`, `thinking`, `tool` or `note`. Text, so a newer server's kind still decodes.
    let kind: String
    var text: String
    var title: String?
    var state: String?
    /// A tool call in words.
    var label: String?
    /// Whether an answer is its turn's last. Nil from a pcode that doesn't say.
    var final: Bool?
    /// How long a thought or the turn a final answer ends took.
    var seconds: Double?
    /// Steps of a prompt's turn that the Mac left out.
    var omitted: Int?
    /// The files a finished answer shows. Nil when it shows none, and from a pcode that
    /// can't send them: only ask for what is listed here.
    var media: [MediaFile]?
    /// The project's files that its words name, or that a step is about.
    var sources: [SourceReference]? = nil
    /// The turn ID (`run_id`) this prompt or finished answer belongs to, for editing or forking.
    var turn: String? = nil
}

/// A file on the Mac, before the phone has it (`mobile_files.py`).
struct MediaFile: Decodable, Equatable, Identifiable {
    /// As the answer writes it.
    let path: String
    var bytes: Int?
    /// Changes with the file.
    var stamp: String?
    /// Of a picture, in pixels, when its header says.
    var width: Int?
    var height: Int?
    /// Of a web page.
    var title: String?
    /// Why the phone can't have it, and whether that won't change.
    var missing: String?
    var refused: Bool?
    /// The Mac hasn't looked at it yet. The row comes again once it has.
    var pending: Bool?

    var id: String { "\(stamp ?? "")|\(path)" }
    var kind: MediaKind { MediaKind(URL(fileURLWithPath: path)) }
    var name: String {
        let name = (path as NSString).lastPathComponent
        return name.removingPercentEncoding ?? name
    }
}

/// One profile on the Mac that usage can be read for (`pcode.profiles`).
struct UsageProfile: Decodable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
}

/// One subscription, and what it has used of its limits.
struct UsagePlan: Decodable, Identifiable, Equatable {
    let provider: String
    let name: String
    /// When it was last read; 0 for never.
    let at: Double
    /// Why it could not be read since, or empty.
    let error: String
    let windows: [UsageWindow]
    /// Limits by model family, which then say more than `windows`.
    let groups: [UsageGroup]
    /// Where the provider shows this plan's usage when no meters are available.
    let manageURL: URL?
    /// Short guidance beside `manageURL` (for example how to enable live meters).
    let manageHint: String?

    var id: String { provider }
    var readAt: Date? { at > 0 ? Date(timeIntervalSince1970: at) : nil }

    /// Clarifies that `codex login` runs on the paired Mac when displayed on iPhone/iPad.
    var displayManageHint: String? {
        guard let manageHint, !manageHint.isEmpty else { return nil }
        let lower = manageHint.lowercased()
        if lower.contains("mac") { return manageHint }
        if lower.contains("codex") || lower.contains("/login") {
            return "\(manageHint) on your Mac"
        }
        return manageHint
    }

    private enum CodingKeys: String, CodingKey {
        case provider, name, at, error, windows, groups
        case manageURL = "manage_url"
        case manageHint = "manage_hint"
    }

    init(
        provider: String, name: String, at: Double, error: String,
        windows: [UsageWindow], groups: [UsageGroup],
        manageURL: URL? = nil, manageHint: String? = nil
    ) {
        self.provider = provider
        self.name = name
        self.at = at
        self.error = error
        self.windows = windows
        self.groups = groups
        self.manageURL = manageURL
        self.manageHint = manageHint
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(String.self, forKey: .provider)
        name = try values.decode(String.self, forKey: .name)
        at = try values.decode(Double.self, forKey: .at)
        error = try values.decode(String.self, forKey: .error)
        windows = try values.decode([UsageWindow].self, forKey: .windows)
        groups = try values.decode([UsageGroup].self, forKey: .groups)
        let rawURL = try values.decodeIfPresent(String.self, forKey: .manageURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawURL, !rawURL.isEmpty, let parsed = URL(string: rawURL),
           parsed.scheme?.lowercased() == "https" {
            manageURL = parsed
        } else {
            manageURL = nil
        }
        let rawHint = try values.decodeIfPresent(String.self, forKey: .manageHint)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        manageHint = rawHint.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// An open `ask_user` request on a session (`src/pcode/mobile_sessions.py`).
struct PendingQuestion: Decodable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let context: String
    let createdAt: String
    let questions: [AskedQuestion]
    let partial: Bool

    private enum CodingKeys: String, CodingKey {
        case id, context, questions, partial
        case createdAt = "created_at"
    }

    init(
        id: String,
        context: String = "",
        createdAt: String = "",
        questions: [AskedQuestion]
    ) {
        self.id = id
        self.context = context
        self.createdAt = createdAt
        self.questions = questions
        partial = false
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        context = try c.decodeIfPresent(String.self, forKey: .context) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        questions = try c.decodeIfPresent([AskedQuestion].self, forKey: .questions) ?? []
        partial = try c.decodeIfPresent(Bool.self, forKey: .partial) ?? false
    }

    var summaryHeader: String { questions.first?.header ?? "" }
    var summaryQuestion: String { questions.first?.question ?? context }
    var questionContext: String? {
        let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// What the server sends. A type this app doesn't know is `unknown`, never an error.
enum ServerMessage: Decodable, Equatable {
    /// `uploadLimit` is the most bytes one attached file can have. Nil from a pcode that
    /// takes none. Without `pings` it doesn't answer a "ping" message, without `usage` a
    /// "usage" one, without `fork` a "fork" one, without `edit` prompts can't be edited,
    /// without `readSync` read state stays on this phone, without `pinSync` pins aren't
    /// synced, and without `doneSync` there is no To Do. Without `reports` it takes none of crashes. `addresses` is where the computer
    /// is, empty when it doesn't say.
    case hello(
        version: Int, uploadLimit: Int? = nil, pings: Bool = false, usage: Bool = false,
        fork: Bool = false, edit: Bool = false, readSync: Bool = false, pinSync: Bool = false,
        doneSync: Bool = false, reports: Bool = false, questions: Bool = false,
        posters: Bool = false, options: Bool = false, addresses: [String] = [])
    /// `spaces` is what they can be narrowed to, empty when that makes no difference.
    case sessions([Session], spaces: [Space] = [])
    case projects([Project])
    case models([Model], efforts: [String], frequent: [String] = [])
    case model(session: String, choice: ModelChoice)
    case transcript(session: String, rows: [Row], truncated: Bool)
    /// `appended` is what to add to the text of rows sent before, by their id.
    case rows(session: String, rows: [Row], appended: [String: String] = [:])
    case status(session: String, working: Bool, queued: [String])
    case ended(session: String, message: String)
    /// The answer to a request; `error` is empty when the session took it. Starting or
    /// forking one also gives its id (and `draft` when a tip fork hands back a running prompt).
    /// For the end of an upload, `file` is how a message's text names it.
    /// For a piece of a file, `piece`; for one that changed since, `media` is what it is now.
    case done(
        tag: String, error: String, session: String?, file: String? = nil, diff: Diff? = nil,
        piece: Piece? = nil, media: MediaFile? = nil, plans: [UsagePlan]? = nil,
        draft: String? = nil, profile: String? = nil, profiles: [UsageProfile]? = nil,
        options: StartOptions? = nil, source: SourceInfo? = nil)
    case changes(session: String, Changes)
    case question(session: String, PendingQuestion?)
    case unknown

    /// A file's diff, `cut` when there is more of it.
    struct Diff: Equatable {
        let patch: String
        let cut: Bool
    }

    /// Part of a file that is `total` bytes long.
    struct Piece: Equatable {
        let data: Data
        let total: Int
    }

    private enum Key: String, CodingKey {
        case type, version, sessions, spaces, session, rows, truncated, message, working, queued, tag, error, projects
        case models, efforts, frequent, choice, effort, file, patch, cut, data, bytes, media, pings, appended, addresses
        case posters, usage, plans, fork, edit, draft, profile, profiles, reports, question, questions, ci, options, source
        case readSync = "read_sync"
        case pinSync = "pin_sync"
        case doneSync = "done_sync"
        case uploadLimit = "upload_limit"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        switch try values.decode(String.self, forKey: .type) {
        case "hello":
            self = .hello(
                version: try values.decode(Int.self, forKey: .version),
                uploadLimit: try values.decodeIfPresent(Int.self, forKey: .uploadLimit),
                pings: try values.decodeIfPresent(Bool.self, forKey: .pings) ?? false,
                usage: try values.decodeIfPresent(Bool.self, forKey: .usage) ?? false,
                fork: try values.decodeIfPresent(Bool.self, forKey: .fork) ?? false,
                edit: try values.decodeIfPresent(Bool.self, forKey: .edit) ?? false,
                readSync: try values.decodeIfPresent(Bool.self, forKey: .readSync) ?? false,
                pinSync: try values.decodeIfPresent(Bool.self, forKey: .pinSync) ?? false,
                doneSync: try values.decodeIfPresent(Bool.self, forKey: .doneSync) ?? false,
                reports: try values.decodeIfPresent(Bool.self, forKey: .reports) ?? false,
                questions: try values.decodeIfPresent(Bool.self, forKey: .questions) ?? false,
                posters: try values.decodeIfPresent(Bool.self, forKey: .posters) ?? false,
                options: try values.decodeIfPresent(Bool.self, forKey: .options) ?? false,
                addresses: try values.decodeIfPresent([String].self, forKey: .addresses) ?? [])
        case "sessions":
            self = .sessions(
                try values.decode([Session].self, forKey: .sessions),
                spaces: try values.decodeIfPresent([Space].self, forKey: .spaces) ?? [])
        case "projects":
            self = .projects(try values.decode([Project].self, forKey: .projects))
        case "models":
            self = .models(
                try values.decode([Model].self, forKey: .models),
                efforts: try values.decode([String].self, forKey: .efforts),
                frequent: try values.decodeIfPresent([String].self, forKey: .frequent) ?? [])
        case "model":
            self = .model(
                session: try values.decode(String.self, forKey: .session),
                choice: ModelChoice(
                    model: try values.decode(String.self, forKey: .choice),
                    effort: try values.decode(String.self, forKey: .effort)))
        case "transcript":
            self = .transcript(
                session: try values.decode(String.self, forKey: .session),
                rows: try values.decode([Row].self, forKey: .rows),
                truncated: try values.decode(Bool.self, forKey: .truncated))
        case "rows":
            self = .rows(
                session: try values.decode(String.self, forKey: .session),
                rows: try values.decode([Row].self, forKey: .rows),
                appended: try values.decodeIfPresent([String: String].self, forKey: .appended) ?? [:])
        case "status":
            self = .status(
                session: try values.decode(String.self, forKey: .session),
                working: try values.decode(Bool.self, forKey: .working),
                queued: try values.decode([String].self, forKey: .queued))
        case "done":
            self = .done(
                tag: try values.decode(String.self, forKey: .tag),
                error: try values.decode(String.self, forKey: .error),
                session: try values.decodeIfPresent(String.self, forKey: .session),
                file: try values.decodeIfPresent(String.self, forKey: .file),
                diff: try values.decodeIfPresent(String.self, forKey: .patch).map {
                    Diff(patch: $0, cut: try values.decodeIfPresent(Bool.self, forKey: .cut) ?? false)
                },
                piece: try values.decodeIfPresent(Data.self, forKey: .data).map {
                    Piece(data: $0, total: try values.decode(Int.self, forKey: .bytes))
                },
                media: try values.decodeIfPresent(MediaFile.self, forKey: .media),
                plans: try values.decodeIfPresent([UsagePlan].self, forKey: .plans),
                draft: try values.decodeIfPresent(String.self, forKey: .draft),
                profile: try values.decodeIfPresent(String.self, forKey: .profile),
                profiles: try values.decodeIfPresent([UsageProfile].self, forKey: .profiles),
                options: try values.decodeIfPresent(StartOptions.self, forKey: .options),
                source: try values.decodeIfPresent(SourceInfo.self, forKey: .source))
        case "changes":
            var changes = try Changes(from: decoder)
            // From a pcode that says more than this app knows, the rest still counts.
            changes.ci = try? values.decodeIfPresent(CommitCI.self, forKey: .ci)
            self = .changes(session: try values.decode(String.self, forKey: .session), changes)
        case "question":
            self = .question(
                session: try values.decode(String.self, forKey: .session),
                try values.decodeIfPresent(PendingQuestion.self, forKey: .question))
        case "ended":
            self = .ended(
                session: try values.decode(String.self, forKey: .session),
                message: try values.decode(String.self, forKey: .message))
        default:
            self = .unknown
        }
    }
}

/// The conversation on screen.
struct Transcript: Equatable {
    /// A session just started gets its own name in place of its launch's (`Launch.id`).
    var session: String
    /// What the Mac is doing, while what is here is this device's guess and not the Mac's.
    private(set) var preview: String?
    private(set) var rows: [Row] = []
    private(set) var truncated = false
    private(set) var isLoaded = false
    private(set) var isWorking = false
    /// Messages sent but not yet seen by the model.
    private(set) var queued: [String] = []
    /// Nil until the Mac says, and with a pcode too old to.
    private(set) var choice: ModelChoice?
    /// Nil until the Mac says, and with a pcode too old to.
    private(set) var changes: Changes?
    /// What the line under the last answer says of CI, if there is one.
    private(set) var ciLine: CommitCI?
    /// Active `ask_user` question for this open session, once synced.
    private(set) var question: PendingQuestion?
    private(set) var hasQuestionSync = false
    /// Why it stopped updating, once it has.
    private(set) var ended: String?

    init(session: String) { self.session = session }

    init(of launch: Launch) {
        session = launch.id
        preview = launch.progress
        rows = launch.rows
        isLoaded = true
        isWorking = launch.problem == nil
    }

    /// This one, kept from earlier, as `session` until the Mac sends it again. What only holds for
    /// a moment is left out.
    func asCopy(of session: String, isWorking: Bool) -> Transcript {
        var copy = self
        copy.session = session
        copy.isWorking = isWorking
        copy.queued = []
        copy.question = nil
        copy.hasQuestionSync = false
        return copy
    }

    mutating func apply(_ message: ServerMessage) {
        switch message {
        case .transcript(session, let rows, let truncated):
            self.rows = rows
            self.truncated = truncated
            isLoaded = true
            preview = nil
            ended = nil
        case .rows(session, let changed, let appended):
            // Before new rows. One that isn't here is of the conversation this replaces.
            for (id, text) in appended {
                if let index = rows.lastIndex(where: { $0.id == id }) { rows[index].text += text }
            }
            for row in changed {
                // Changes are nearly always to the newest rows.
                if let index = rows.lastIndex(where: { $0.id == row.id }) {
                    rows[index] = row
                } else {
                    rows.append(row)
                }
            }
        case .status(session, let working, let queued):
            isWorking = working
            self.queued = queued
            updateCILine()
        case .model(session, let choice):
            self.choice = choice
        case .changes(session, let changes):
            self.changes = changes
            updateCILine()
        case .question(session, let pending):
            question = pending
            hasQuestionSync = true
        case .ended(session, let message):
            ended = message
            isWorking = false
            queued = []
        default:
            break
        }
    }

    private mutating func updateCILine() {
        ciLine = CommitCI.line(after: ciLine, changes?.ci, isRunning: isWorking)
    }
}
