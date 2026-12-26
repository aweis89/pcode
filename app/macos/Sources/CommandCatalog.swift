import CryptoKit
import Foundation

/// One `/` command, in the shape `SessionController.session_state()` sends
/// (`src/pcode/controller.py`), plus where the app runs it.
struct SlashCommand: Codable, Equatable, Sendable {
    /// Who runs a command typed in the native composer.
    enum Handling: String, Codable, Sendable {
        /// The session host: send it with the client's `command` intent.
        case session
        /// A terminal command the app doesn't offer (`hiddenCommands`): the
        /// router answers it, usually with a toast saying why it isn't here.
        case terminal
        /// The app itself (a native view, picker or composer action).
        case native
    }

    var name: String
    var description: String
    var arguments: [String] = []
    var aliases: [String] = []
    var freeArguments = false
    var group = "Other"
    var argumentDescriptions: [String: String] = [:]
    /// The controller completer pcode runs locally for it (`aside_completions`
    /// for `/btw`), if any.
    var completer: String?
    /// Completes `$MODEL` words from the model list (`/btw`).
    var models = false
    var handling: Handling = .session

    enum CodingKeys: String, CodingKey {
        case name, description, arguments, aliases, group, completer, models, handling
        case freeArguments = "free_arguments"
        case argumentDescriptions = "argument_descriptions"
    }

    init(
        _ name: String, _ description: String, arguments: [String] = [], aliases: [String] = [],
        freeArguments: Bool = false, group: String = "Other", argumentDescriptions: [String: String] = [:],
        completer: String? = nil, models: Bool = false, handling: Handling = .session
    ) {
        self.name = name
        self.description = description
        self.arguments = arguments
        self.aliases = aliases
        self.freeArguments = freeArguments
        self.group = group
        self.argumentDescriptions = argumentDescriptions
        self.completer = completer
        self.models = models
        self.handling = handling
    }

    /// Lenient: the host may add keys, an older one may lack some, and a
    /// malformed field falls back to its default. Only a missing or non-string
    /// `name` fails, which drops this command from a snapshot.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        description = (try? values.decodeIfPresent(String.self, forKey: .description)) ?? ""
        arguments = values.lossyStrings(.arguments)
        aliases = values.lossyStrings(.aliases)
        freeArguments = (try? values.decodeIfPresent(Bool.self, forKey: .freeArguments)) ?? false
        group = (try? values.decodeIfPresent(String.self, forKey: .group)) ?? "Other"
        argumentDescriptions = values.lossyStringMap(.argumentDescriptions)
        completer = (try? values.decodeIfPresent(String.self, forKey: .completer)) ?? nil
        models = (try? values.decodeIfPresent(Bool.self, forKey: .models)) ?? false
        handling = (try? values.decodeIfPresent(Handling.self, forKey: .handling)) ?? .session
    }
}

/// Decodes to nil instead of failing, so one bad element drops alone.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

private extension KeyedDecodingContainer {
    /// The strings of an array, skipping other elements; empty if absent or not an array.
    func lossyStrings(_ key: Key) -> [String] {
        ((try? decodeIfPresent([Lossy<String>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
    }

    /// The string values of an object, skipping others.
    func lossyStringMap(_ key: Key) -> [String: String] {
        ((try? decodeIfPresent([String: Lossy<String>].self, forKey: key)) ?? nil)?.compactMapValues(\.value) ?? [:]
    }

    /// An object of string lists, skipping non-list values and non-string elements.
    func lossyLists(_ key: Key) -> [String: [String]] {
        let decoded = (try? decodeIfPresent([String: Lossy<[Lossy<String>]>].self, forKey: key)) ?? nil
        return decoded?.compactMapValues { $0.value?.compactMap(\.value) } ?? [:]
    }

    /// The elements of an array that decode, skipping the rest.
    func lossyArray<Element: Decodable>(_ key: Key) -> [Element] {
        ((try? decodeIfPresent([Lossy<Element>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
    }
}

/// The native composer's `/` menu: the app's own commands (static, below)
/// plus the session's, from the host's session state or a saved snapshot of it.
///
/// Completion follows `SlashCompleter.get_completions` in
/// `src/pcode/commands.py`. See dev/native-app-plan.md, "3b. Native composer".
struct CommandCatalog: Equatable, Sendable {
    /// The catalog parts of a host's `session_state`, which is also what is saved.
    struct Snapshot: Codable, Equatable, Sendable {
        var commands: [SlashCommand] = []
        /// Dynamic argument lists by command name (`/mcp`, `/jobs`, ...).
        var arguments: [String: [String]] = [:]
        var skills: [String] = []
        /// For `$MODEL` completion and local `/model` picker.
        var models: [String] = []
        /// Configured model teams (`[{"name", "lead", "worker"}]`), for picker display.
        var teams: [ModelTeamInfo] = []
        /// What Auto would choose, for the picker's row before a host attaches; nil when not offered.
        var autoChoice: AutoPickInfo?

        enum CodingKeys: String, CodingKey {
            case commands, arguments, skills, models, teams
            case autoChoice = "auto_choice"
        }

        init(
            commands: [SlashCommand] = [],
            arguments: [String: [String]] = [:],
            skills: [String] = [],
            models: [String] = [],
            teams: [ModelTeamInfo] = [],
            autoChoice: AutoPickInfo? = nil
        ) {
            self.commands = commands
            self.arguments = arguments
            self.skills = skills
            self.models = models
            self.teams = teams
            self.autoChoice = autoChoice
        }

        init(from decoder: Decoder) throws {
            // Lenient throughout: a malformed command or value drops alone.
            let values = try decoder.container(keyedBy: CodingKeys.self)
            commands = values.lossyArray(.commands)
            arguments = values.lossyLists(.arguments)
            skills = values.lossyStrings(.skills)
            models = values.lossyStrings(.models)
            teams = values.lossyArray(.teams)
            autoChoice = try? values.decodeIfPresent(AutoPickInfo.self, forKey: .autoChoice)
        }

        /// From a `session_state` payload already parsed with `JSONSerialization`;
        /// nil when it holds no catalog.
        init?(sessionState: [String: Any]) {
            let parts = sessionState.filter { ["commands", "arguments", "skills", "models", "teams", "auto_choice"].contains($0.key) }
            guard parts["commands"] != nil, JSONSerialization.isValidJSONObject(parts),
                  let data = try? JSONSerialization.data(withJSONObject: parts),
                  let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
            self = decoded
        }

        /// From a raw `session_state` JSON object (extra keys ignored).
        init(sessionStateJSON data: Data) throws {
            self = try JSONDecoder().decode(Snapshot.self, from: data)
        }
    }

    /// One completion: replace the last `replaceLength` UTF-16 units before the
    /// caret with `text`.
    struct Completion: Equatable, Sendable {
        let text: String
        let replaceLength: Int
        /// What the menu shows; `text` unless it differs.
        let display: String
        /// The description column.
        let meta: String
    }

    var snapshot: Snapshot
    /// When set, replaces `builtInCommands` + `snapshot.commands` (used by the `/btw`
    /// side-chat editor, which runs only its own side commands).
    var overrideCommands: [SlashCommand]?
    /// Session commands hidden from this catalog (for example `/btw` in Conductor,
    /// where the side-chat drawer is not mounted).
    var excludedCommands: Set<String>

    /// Commands omitted from Conductor's slash menu and help sheet.
    static let conductorExcludedCommands: Set<String> = ["/btw", "/side"]

    init(
        snapshot: Snapshot = Snapshot(),
        overrideCommands: [SlashCommand]? = nil,
        excludedCommands: Set<String> = []
    ) {
        self.snapshot = snapshot
        self.overrideCommands = overrideCommands
        self.excludedCommands = excludedCommands
    }

    /// Every command the composer offers: the app's, then the session's.
    /// A session command never shadows a terminal one (pcode refuses those names).
    var commands: [SlashCommand] {
        if let overrideCommands { return overrideCommands }
        let builtIn = Set(Self.builtInCommands.flatMap { [$0.name] + $0.aliases }).union(Self.hiddenCommands)
        return Self.builtInCommands + snapshot.commands.filter { command in
            !builtIn.contains(command.name)
                && !excludedCommands.contains(command.name)
                && !command.aliases.contains(where: excludedCommands.contains)
        }.map(Self.nativeDescription)
    }

    /// Bare `/browser` shows or hides the session's browser. Of the host's modes, the app
    /// offers those that do something else, in its own words; `live` is what bare does.
    static let browserModes = [
        "launch": "Have the agent use a Chrome window of its own instead",
        "attach": "Have the agent use your own Chrome, signed in as you",
        "off": "Quit the browser and take it from the agent",
    ]
    static let browserDescription = "Show or hide the browser you share with the agent"

    private static func nativeDescription(_ command: SlashCommand) -> SlashCommand {
        guard command.name == "/browser" else { return command }
        var shown = command
        shown.description = browserDescription
        shown.arguments = command.arguments.filter { browserModes[$0] != nil }
        shown.argumentDescriptions = browserModes
        shown.freeArguments = false
        shown.completer = nil
        return shown
    }

    /// The command for a name or alias.
    func find(_ name: String) -> SlashCommand? {
        commands.first { $0.name == name || $0.aliases.contains(name) }
    }

    /// Whether typing `name` runs something: an offered command or alias, or a
    /// terminal one the router answers (`hiddenCommands`, outside override catalogs).
    func recognizes(_ name: String) -> Bool {
        find(name) != nil || (overrideCommands == nil && Self.hiddenCommands.contains(name))
    }

    /// Whether `fragment` could still become a name `recognizes` as typing continues.
    func hasCommand(startingWith fragment: String) -> Bool {
        commands.contains { ([$0.name] + $0.aliases).contains { $0.hasPrefix(fragment) } }
            || (overrideCommands == nil && Self.hiddenCommands.contains { $0.hasPrefix(fragment) })
    }

    /// Before the host's catalog arrives only the app's own commands are known, so an
    /// unrecognized name may just be a session command not loaded yet.
    var knowsSessionCommands: Bool { overrideCommands != nil || !snapshot.commands.isEmpty }

    /// Who runs a submitted command line, as `runs_in_terminal` in
    /// `src/pcode/controller.py` decides: a terminal command by name or alias,
    /// and `/new PROMPT` (which starts a host beside this one), are not the
    /// session's. Everything else, unknown commands included, goes to the host.
    func handling(for line: String) -> SlashCommand.Handling {
        let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let first = parts.first else { return .session }
        let name = String(first)
        // `background_prompt`: `/new` with a prompt; bare `/new` resets the session.
        if name == "/new", parts.count == 2, !parts[1].allSatisfy(\.isWhitespace) { return .native }
        // Bare `/browser` shows or hides the browser; `/browser launch|attach|off`
        // are the host's.
        if name == "/browser", parts.count == 1 || parts[1].allSatisfy(\.isWhitespace) { return .native }
        // Bare `/agents` opens the Sub-agent Overview; `/agents ...`
        // with arguments goes to the host for policy changes and status.
        if name == "/agents" {
            return (parts.count == 1 || parts[1].allSatisfy(\.isWhitespace)) ? .native : .session
        }
        if Self.builtInCommands.contains(where: { $0.name == name || $0.aliases.contains(name) }) { return .native }
        return Self.hiddenCommands.contains(name) ? .terminal : .session
    }

    /// Completions for the composer's text around the caret, as pcode's `/` menu offers them.
    ///
    /// A `$model` word being typed anywhere in a prompt or `/btw` completes from
    /// the model list. Otherwise only a single-line `/command` with nothing after
    /// the caret completes: its name (or an alias) until the first space, then
    /// its argument from the dynamic list or the fixed one.
    func completions(before: String, after: String = "") -> [Completion] {
        if namesTargets(before) {
            if after.first.map({ $0.isWhitespace }) ?? true {
                return modelCompletions(before)
            }
        }
        if before.contains("\n") || after.contains("\n") || !after.isEmpty || !before.hasPrefix("/") {
            return []
        }
        let typed = (before as NSString).length
        if !before.contains(where: \.isWhitespace) {
            return commands
                .filter { ([$0.name] + $0.aliases).contains { $0.hasPrefix(before) } }
                .map { Completion(text: $0.name, replaceLength: typed, display: $0.name, meta: $0.description) }
        }
        let words = before.split(whereSeparator: \.isWhitespace)
        let name = String(words[0])
        // `text.split(maxsplit=1)`: the rest, leading whitespace dropped, trailing kept.
        let prefix = words.count > 1
            ? String(before[before.index(after: before.firstIndex(where: \.isWhitespace)!)...].drop(while: \.isWhitespace))
            : ""
        guard let command = find(name) else { return [] }
        let length = (prefix as NSString).length
        // Mirrors `SlashCompleter.get_completions` in `src/pcode/commands.py`:
        // commands with a custom `argument_completer` still complete their fixed
        // first-word `arguments` (e.g. `/login`, `/chain`, `/accounts`, and leading
        // flags on `/allow-writes`), plus any completer logic mirrored natively here.
        if let completer = command.completer {
            guard !prefix.contains(where: \.isWhitespace) else {
                return []
            }
            var results = command.arguments
                .filter { $0.hasPrefix(prefix) }
                .map {
                    Completion(
                        text: $0,
                        replaceLength: length,
                        display: $0,
                        meta: command.argumentDescriptions[$0] ?? "")
                }
            if completer == "login_completions" {
                results.append(contentsOf: loginProfileCompletions(prefix))
            }
            return results
        }
        var arguments = snapshot.arguments[command.name] ?? command.arguments
        // The host says which of its modes make sense now, `live` among them.
        if command.name == "/browser" { arguments.removeAll { Self.browserModes[$0] == nil } }
        return arguments.filter { $0.hasPrefix(prefix) }.map {
            Completion(text: $0, replaceLength: length, display: $0, meta: command.argumentDescriptions[$0] ?? "")
        }
    }

    /// `_names_targets`: the text ends in a `$`/`+` word in a prompt or `/btw`,
    /// not in a `!command` (whose `$` is the shell's) or another slash command.
    private func namesTargets(_ text: String) -> Bool {
        guard let word = Self.typedWord(text), !text.drop(while: \.isWhitespace).hasPrefix("!") else { return false }
        let btw = find("/btw").flatMap { ($0.models || $0.completer != nil) ? $0 : nil }
        if text.hasPrefix("/") {
            guard let btw else { return false }
            let first = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            return ([btw.name] + btw.aliases).contains(first)
        }
        return btw != nil || !snapshot.models.isEmpty || word.hasPrefix("+")
    }

    /// `pcode.preferences.EFFORTS`, which `+effort` words complete from.
    static let efforts = ["low", "medium", "high", "xhigh", "default"]

    /// Providers supporting named profiles (`/login PROVIDER@PROFILE`):
    /// `sorted({"openai-codex", *API_KEY_PROVIDERS})` in `src/pcode/accounts.py`.
    static let loginProfileProviders = [
        "alibaba", "anthropic", "cerebras", "crusoe", "deepseek", "fireworks",
        "google", "groq", "heroku", "moonshotai", "nebius", "openai", "openai-chat",
        "openai-codex", "openai-responses", "openrouter", "ovhcloud", "sambanova",
        "together", "vercel", "xai", "zai",
    ]

    /// `SessionController.login_completions`: `PROVIDER@` suggestions for `/login PROVIDER@PROFILE`.
    private func loginProfileCompletions(_ prefix: String) -> [Completion] {
        guard !prefix.isEmpty, !prefix.contains("@"), !prefix.contains(where: \.isWhitespace) else {
            return []
        }
        let needle = PickMatch.casefold(prefix)
        let length = (prefix as NSString).length
        return Self.loginProfileProviders.compactMap { provider in
            let entry = "\(provider)@"
            guard PickMatch.casefold(entry).hasPrefix(needle), entry != prefix else { return nil }
            return Completion(text: entry, replaceLength: length, display: entry, meta: "Add named profile")
        }
    }

    /// `aside_completions`: after a `+` (bare, or ending a `$model` word) the
    /// effort levels; otherwise models for a `$model` word.
    private func modelCompletions(_ text: String) -> [Completion] {
        guard let word = Self.typedWord(text) else { return [] }
        if let plus = word.lastIndex(of: "+") {
            let effort = String(word[word.index(after: plus)...])
            let folded = PickMatch.casefold(effort)
            let length = (effort as NSString).length
            return Self.efforts.filter { $0.hasPrefix(folded) }
                .map { Completion(text: $0, replaceLength: length, display: "+" + $0, meta: "") }
        }
        guard word.hasPrefix("$") else { return [] }
        let fragment = String(word.dropFirst())
        let needle = PickMatch.casefold(fragment)
        let length = (word as NSString).length
        return snapshot.models
            .filter { !$0.hasPrefix("team:") }
            .filter { needle.isEmpty || PickMatch.casefold($0).contains(needle) }
            .map { Completion(text: "$" + $0, replaceLength: length, display: $0, meta: "") }
    }

    /// `aside.typed_word`: the `$` or `+` word ending the text, if any.
    static func typedWord(_ text: String) -> String? {
        guard let last = text.last, !last.isWhitespace,
              let word = text.split(whereSeparator: \.isWhitespace).last else { return nil }
        return word.hasPrefix("$") || word.hasPrefix("+") ? String(word) : nil
    }

    // MARK: The app's commands

    /// The commands Pcode.app runs itself (`NativeCommands.route(for:)`, the
    /// "Native command routes" table in dev/native-app-plan.md), as the `/` menu and
    /// `/help` offer them. Every name here and in `hiddenCommands` is in
    /// `TERMINAL_COMMANDS` (`src/pcode/controller.py`), so the host never claims
    /// them; tests keep the three in step.
    ///
    /// Names, arguments and descriptions are the app's own, not a copy of the
    /// terminal's `Command(...)` registrations in `src/pcode/app.py`: only what
    /// works here is offered. `/config` lists every setting key at run time; only
    /// its subcommands are here.
    static let builtInCommands: [SlashCommand] = [
        SlashCommand("/help", "List available commands", aliases: ["/commands"], group: "App", handling: .native),
        SlashCommand(
            "/config", "Open Settings, or list / diff / get / set / unset a key",
            arguments: ["list", "diff", "get", "set", "unset"], freeArguments: true, group: "App", handling: .native),
        SlashCommand("/quit", "Close this session's pane, ending its host", aliases: ["/exit"], group: "App", handling: .native),
        SlashCommand("/status", "Show model, workspace, session, and context usage", group: "Inspect", handling: .native),
        SlashCommand("/tools", "Show shell commands and jobs in the Inspector", group: "Inspect", handling: .native),
        SlashCommand("/diffs", "Show changed files as diffs in the Inspector", group: "Inspect", handling: .native),
        SlashCommand(
            "/agents", "Inspect sub-agents, or set this session's workers",
            arguments: ["status", "off", "auto", "prefer", "inherit", "model", "effort"], freeArguments: true,
            group: "Inspect", handling: .native),
        SlashCommand("/links", "Pick a URL from this conversation and open it", group: "Inspect", handling: .native),
        SlashCommand("/copy", "Copy a response, or a quote or code block from it", group: "Inspect", handling: .native),
        SlashCommand("/tree", "Browse the conversation tree and fork from any point", group: "Inspect", handling: .native),
        SlashCommand(
            "/switch", "Search sessions by title or content, or open an ID",
            aliases: ["/resume", "/attach"], freeArguments: true, group: "Session", handling: .native),
        SlashCommand(
            "/todo", "Add a backlog task, or browse and start project tasks",
            freeArguments: true, group: "Session", handling: .native),
        SlashCommand(
            "/fork", "Fork to a parallel session; a prompt runs in background",
            freeArguments: true, group: "Session", handling: .native),
        SlashCommand("/restart", "Restart the host on current pcode, continuing any turn", group: "Session", handling: .native),
        SlashCommand(
            "/show-thinking", "Show the model's thinking: on / off; bare toggles",
            arguments: ["on", "off"], group: "Display", handling: .native),
        SlashCommand(
            "/group-tools", "Fold tool-call runs into one row: on / off; bare toggles",
            arguments: ["on", "off"], group: "Display", handling: .native),
        SlashCommand(
            "/prompt-style", "Prompt style: band/left-wash/right-pill/bar; bare cycles",
            arguments: ["band", "left-wash", "right-pill", "bar"], group: "Display", handling: .native),
    ]

    /// Terminal commands the app doesn't offer, because they do nothing here or
    /// repeat a native control (`/stop` is `/quit`, `/paste-image` is ⌘V). Typed
    /// anyway, the router answers them (mostly with a toast saying why) rather
    /// than sending them to the host.
    static let hiddenCommands: Set<String> = [
        "/bind", "/unbind", "/stop", "/detach", "/paste-image",
        "/show-activity", "/show-tasks", "/autohide-tasks", "/show-edits", "/show-commands",
        "/theme", "/syntax", "/theme-preview", "/redraw",
    ]

    // MARK: The /btw side chat's commands

    /// Side-chat commands that require an existing `/btw` thread (`btw_view.THREAD_COMMANDS`
    /// plus `/copy`, matching `ComposerSession.submitBtw`).
    static let btwThreadCommands: [SlashCommand] = [
        SlashCommand("/merge", "Merge this thread into the conversation", handling: .native),
        SlashCommand(
            "/summarize", "Send the model a summary of this thread: [focus]",
            freeArguments: true, handling: .native),
        SlashCommand("/copy", "Copy the latest answer in this thread", handling: .native),
    ]

    /// Side-chat commands available even before a thread exists (on `newBtwThread`).
    static let btwBaseCommands: [SlashCommand] = [
        SlashCommand("/stop", "Stop running side answers", handling: .native),
        SlashCommand("/close", "Back to the conversation", handling: .native),
        SlashCommand(
            "/btw", "Start a new side thread", aliases: ["/side"],
            freeArguments: true, models: true, handling: .native),
    ]

    /// The catalog for the native `/btw` drawer's editor: side commands (plus thread
    /// actions when a thread is shown) and `$model`/`+effort` completion from `models`.
    static func btw(hasThread: Bool, models: [String] = []) -> CommandCatalog {
        let commands = hasThread ? (btwThreadCommands + btwBaseCommands) : btwBaseCommands
        let singleModels = models.filter { !$0.hasPrefix("team:") }
        return CommandCatalog(snapshot: Snapshot(models: singleModels), overrideCommands: commands)
    }
}

/// Saves and loads catalog snapshots so the `/` menu works on the first frame,
/// before the host answers: one file per workspace, plus the last one saved
/// anywhere for a workspace opened for the first time.
///
/// Files live in `~/Library/Application Support/<bundle id>/composer-catalog/`
/// as `<sha256 of the workspace path>.json` and `last.json`. Only commands,
/// arguments and models are kept: skills are commands already.
struct CatalogStore: Sendable {
    let directory: URL

    init(directory: URL = CatalogStore.defaultDirectory) {
        self.directory = directory
    }

    static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.pcode.terminal")
            .appendingPathComponent("composer-catalog")
    }

    static let lastName = "last.json"

    /// The workspace's file name: the SHA-256 of its resolved path (as
    /// Python's `Path.resolve()`, so `/tmp/x` and `/private/tmp/x` agree), in hex.
    static func fileName(for workspace: String) -> String {
        let path = FileIndex.canonical(URL(fileURLWithPath: workspace)).path
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    /// Write `snapshot` for `workspace` and (unless `updateLast` is false) as the global last one. Best effort.
    @discardableResult
    func save(_ snapshot: CommandCatalog.Snapshot, workspace: String, updateLast: Bool = true) -> Bool {
        let kept = CommandCatalog.Snapshot(
            commands: snapshot.commands,
            arguments: snapshot.arguments,
            models: snapshot.models,
            teams: snapshot.teams,
            autoChoice: snapshot.autoChoice
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(kept) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(Self.fileName(for: workspace)), options: .atomic)
            if updateLast {
                try data.write(to: directory.appendingPathComponent(Self.lastName), options: .atomic)
            }
            return true
        } catch {
            return false
        }
    }

    /// The workspace's snapshot, else the last one saved, else nil.
    func load(workspace: String) -> CommandCatalog.Snapshot? {
        for name in [Self.fileName(for: workspace), Self.lastName] {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
               let snapshot = try? JSONDecoder().decode(CommandCatalog.Snapshot.self, from: data) {
                return snapshot
            }
        }
        return nil
    }

    /// The catalog to show before the host connects: saved, or built-ins only.
    func catalog(workspace: String, excludedCommands: Set<String> = []) -> CommandCatalog {
        CommandCatalog(snapshot: load(workspace: workspace) ?? .init(), excludedCommands: excludedCommands)
    }
}
