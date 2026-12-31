import Foundation
import Testing
@testable import Pcode

/// The native `/` menu must complete as pcode's `SlashCompleter` does.
struct CommandCatalogTests {
    /// A trimmed `session_state` as the host sends it.
    static let sessionState = """
    {
      "model": "anthropic:claude",
      "workspace": "/tmp/w",
      "commands": [
        {"name": "/model", "description": "Switch model", "arguments": [], "aliases": [],
         "free_arguments": true, "group": "Model", "argument_descriptions": {},
         "completer": "model_completions", "models": false},
        {"name": "/btw", "description": "Ask a side question", "arguments": [], "aliases": ["/aside"],
         "free_arguments": true, "group": "Inspect", "argument_descriptions": {},
         "completer": "aside_completions", "models": true},
        {"name": "/compact", "description": "Summarize history", "arguments": ["now", "never"],
         "aliases": [], "free_arguments": false, "group": "History",
         "argument_descriptions": {"now": "Compact right away"}, "completer": null, "models": false},
        {"name": "/mcp", "description": "MCP servers", "arguments": [], "aliases": [],
         "free_arguments": true, "group": "Tools", "argument_descriptions": {}, "completer": null, "models": false},
        {"name": "/help", "description": "shadowed by the terminal's"},
        {"name": "/review", "description": "Skill: review code", "group": "Skills"}
      ],
      "arguments": {"/mcp": ["github", "linear"]},
      "skills": ["/review"],
      "models": ["anthropic:claude-opus", "openai:gpt-5", "anthropic:claude-haiku"]
    }
    """

    private func catalog() throws -> CommandCatalog {
        CommandCatalog(snapshot: try .init(sessionStateJSON: Data(Self.sessionState.utf8)))
    }

    private func texts(_ completions: [CommandCatalog.Completion]) -> [String] {
        completions.map(\.text)
    }

    // MARK: Decoding

    @Test func decodesSessionState() throws {
        let snapshot = try CommandCatalog.Snapshot(sessionStateJSON: Data(Self.sessionState.utf8))
        #expect(snapshot.commands.count == 6)
        #expect(snapshot.commands[2].argumentDescriptions == ["now": "Compact right away"])
        #expect(snapshot.commands[1].aliases == ["/aside"])
        #expect(snapshot.commands[1].models)
        #expect(snapshot.commands[0].freeArguments)
        #expect(snapshot.commands[5].group == "Skills")
        #expect(snapshot.commands[5].handling == .session)
        #expect(snapshot.arguments == ["/mcp": ["github", "linear"]])
        #expect(snapshot.skills == ["/review"])
        #expect(snapshot.models.count == 3)
    }

    @Test func decodesAParsedDictionary() throws {
        let object = try JSONSerialization.jsonObject(with: Data(Self.sessionState.utf8)) as! [String: Any]
        let snapshot = try #require(CommandCatalog.Snapshot(sessionState: object))
        #expect(snapshot.commands.map(\.name).contains("/compact"))
        #expect(CommandCatalog.Snapshot(sessionState: ["model": "x"]) == nil)
    }

    @Test func builtInCommandsWinAndComeFirst() throws {
        let catalog = try catalog()
        #expect(catalog.commands.first?.name == "/help")
        #expect(catalog.commands.filter { $0.name == "/help" }.count == 1)
        #expect(catalog.find("/help")?.handling == .native)
        #expect(catalog.find("/resume")?.name == "/switch")
        #expect(catalog.find("/attach")?.name == "/switch")
        // Terminal-only commands stay out of the menu.
        #expect(catalog.find("/theme") == nil)
        #expect(catalog.find("/stop") == nil)
        #expect(catalog.find("/diffs")?.handling == .native)
        #expect(catalog.find("/review")?.handling == .session)
    }

    @Test func offeredAndHiddenMatchPythonsSet() {
        // TERMINAL_COMMANDS in src/pcode/controller.py.
        let expected: Set<String> = [
            "/help", "/commands", "/config", "/bind", "/unbind", "/quit", "/exit", "/status", "/tools",
            "/diffs", "/links", "/copy", "/paste-image", "/tree", "/agents", "/resume", "/import", "/todo", "/attach", "/switch",
            "/fork", "/restart", "/stop", "/detach", "/show-activity", "/show-tasks", "/autohide-tasks",
            "/show-thinking", "/show-edits", "/show-commands", "/group-tools", "/prompt-style", "/theme", "/syntax",
            "/theme-preview", "/redraw",
        ]
        let offered = Set(CommandCatalog.builtInCommands.flatMap { [$0.name] + $0.aliases })
        #expect(offered.isDisjoint(with: CommandCatalog.hiddenCommands))
        #expect(offered.union(CommandCatalog.hiddenCommands) == expected)
    }

    // MARK: Completion

    @Test func openInClaudeRunsHereAndCatchingUpInTheSession() throws {
        #expect(try catalog().handling(for: "/open-in-claude") == .native)
        #expect(try catalog().handling(for: "/catch-up") == .session)
    }

    @Test func namePrefixIncludesAliases() throws {
        let catalog = try catalog()
        #expect(texts(catalog.completions(before: "/co")) == ["/help", "/config", "/copy", "/compact"])
        #expect(texts(catalog.completions(before: "/as")) == ["/btw"])
        let first = try #require(catalog.completions(before: "/di").first)
        #expect(first == .init(text: "/diffs", replaceLength: 3, display: "/diffs",
                               meta: "Show changed files as diffs in the Inspector"))
    }

    /// The `/` menu's description column holds `maxMetaColumns` characters before it cuts
    /// a line short, so the app's own commands say what they do within that.
    @Test func appCommandDescriptionsFitTheMenuColumn() {
        let commands = CommandCatalog.builtInCommands
            + CommandCatalog.btwThreadCommands + CommandCatalog.btwBaseCommands
        for command in commands {
            #expect(command.description.count <= CompletionLayer.maxMetaColumns,
                    "\(command.name)'s description is cut short in the / menu")
            #expect(!command.description.isEmpty, "\(command.name) has no description")
        }
    }

    @Test func bareSlashListsEverything() throws {
        let catalog = try catalog()
        #expect(catalog.completions(before: "/").count == catalog.commands.count)
    }

    @Test func fixedArgumentsWithDescriptions() throws {
        let catalog = try catalog()
        let completions = catalog.completions(before: "/compact n")
        #expect(completions == [
            .init(text: "now", replaceLength: 1, display: "now", meta: "Compact right away"),
            .init(text: "never", replaceLength: 1, display: "never", meta: ""),
        ])
        #expect(texts(catalog.completions(before: "/show-thinking ")) == ["on", "auto", "off"])
        #expect(catalog.completions(before: "/show-thinking o ").isEmpty)
    }

    @Test func dynamicArgumentsReplaceFixedOnes() throws {
        #expect(texts(try catalog().completions(before: "/mcp li")) == ["linear"])
    }

    @Test func aliasFindsArguments() throws {
        #expect(texts(try catalog().completions(before: "/exit ")).isEmpty)
        #expect(texts(try catalog().completions(before: "/resume ")).isEmpty)
    }

    @Test func onlyOneLineWithNothingAfterTheCaret() throws {
        let catalog = try catalog()
        #expect(catalog.completions(before: "/co", after: "x").isEmpty)
        #expect(catalog.completions(before: "hi\n/co").isEmpty)
        #expect(catalog.completions(before: "/co", after: "\nmore").isEmpty)
        #expect(catalog.completions(before: "co").isEmpty)
        #expect(catalog.completions(before: "/nope ").isEmpty)
    }

    @Test func commandsWithTheirOwnCompleterAreSkipped() throws {
        #expect(try catalog().completions(before: "/model op").isEmpty)
    }

    @Test func loginCompletesFixedProvidersAndNamedProfilePrefixes() {
        let login = SlashCommand(
            "/login", "Sign in",
            arguments: ["claude", "openai-codex", "antigravity", "google-cloud"],
            freeArguments: true,
            group: "Model",
            argumentDescriptions: [
                "claude": "Sign in to Claude Code",
                "openai-codex": "Sign in to OpenAI Codex (ChatGPT account)",
                "antigravity": "Sign in to Antigravity",
                "google-cloud": "Sign in to Google Cloud ADC",
            ],
            completer: "login_completions")
        let chain = SlashCommand(
            "/chain", "Manage chains",
            arguments: ["list", "add", "show", "remove", "backup"],
            freeArguments: true,
            group: "Model",
            argumentDescriptions: ["list": "List chains"],
            completer: "chain_completions")
        let catalog = CommandCatalog(snapshot: .init(commands: [login, chain]))

        // Bare `/login ` lists fixed login sources with their descriptions, without `@` profiles yet.
        let bare = catalog.completions(before: "/login ")
        #expect(texts(bare) == ["claude", "openai-codex", "antigravity", "google-cloud"])
        #expect(bare.first == .init(
            text: "claude", replaceLength: 0, display: "claude", meta: "Sign in to Claude Code"))

        // Prefix filters fixed providers and appends matching `PROVIDER@` suggestions.
        let ope = catalog.completions(before: "/login ope")
        #expect(texts(ope) == [
            "openai-codex",
            "openai@", "openai-chat@", "openai-codex@", "openai-responses@", "openrouter@",
        ])
        #expect(ope.first?.replaceLength == 3)
        #expect(ope.last == .init(
            text: "openrouter@", replaceLength: 3, display: "openrouter@", meta: "Add named profile"))

        // Case-insensitive profile prefix, stops once `@` or a trailing space is typed.
        #expect(texts(catalog.completions(before: "/login ANT")) == ["anthropic@"])
        #expect(catalog.completions(before: "/login openai@").isEmpty)
        #expect(catalog.completions(before: "/login openai@work").isEmpty)
        #expect(catalog.completions(before: "/login claude ").isEmpty)

        // Other custom-completer commands with fixed first-word arguments complete them too.
        #expect(texts(catalog.completions(before: "/chain l")) == ["list"])
        #expect(catalog.completions(before: "/chain list ").isEmpty)
    }

    @Test func modelWordsComplete() throws {
        let catalog = try catalog()
        let completions = catalog.completions(before: "/btw $claude")
        #expect(texts(completions) == ["$anthropic:claude-opus", "$anthropic:claude-haiku"])
        #expect(completions.first?.replaceLength == 7)
        #expect(completions.first?.display == "anthropic:claude-opus")
        // In a prompt too, and by alias.
        #expect(texts(catalog.completions(before: "explain this $gpt")) == ["$openai:gpt-5"])
        #expect(texts(catalog.completions(before: "/aside $GPT", after: " rest")) == ["$openai:gpt-5"])
        // Not in a shell line or another command, nor with text glued after the caret.
        #expect(catalog.completions(before: "!echo $gpt").isEmpty)
        #expect(catalog.completions(before: "/compact $gpt").isEmpty)
        #expect(catalog.completions(before: "hi $gpt", after: "x").isEmpty)
    }

    @Test func effortWordsComplete() throws {
        let catalog = try catalog()
        let completions = catalog.completions(before: "/btw +hi")
        #expect(completions == [.init(text: "high", replaceLength: 2, display: "+high", meta: "")])
        #expect(texts(catalog.completions(before: "why $gpt+")) == CommandCatalog.efforts)
        #expect(texts(catalog.completions(before: "why +X")) == ["xhigh"])
        #expect(catalog.completions(before: "why +zzz").isEmpty)
    }

    @Test func btwCatalogOffersThreadCommandsOnlyWhenThreadIsShown() {
        let models = ["anthropic:claude-opus", "openai:gpt-5"]
        let withThread = CommandCatalog.btw(hasThread: true, models: models)
        #expect(texts(withThread.completions(before: "/")) == [
            "/merge", "/summarize", "/copy", "/stop", "/close", "/btw",
        ])
        #expect(texts(withThread.completions(before: "/su")) == ["/summarize"])
        #expect(texts(withThread.completions(before: "/me")) == ["/merge"])
        #expect(texts(withThread.completions(before: "/si")) == ["/btw"])
        #expect(withThread.completions(before: "/help").isEmpty)
        #expect(withThread.completions(before: "/summarize focus").isEmpty)
        #expect(texts(withThread.completions(before: "check $claude")) == ["$anthropic:claude-opus"])
        #expect(texts(withThread.completions(before: "/btw $gpt")) == ["$openai:gpt-5"])
        #expect(texts(withThread.completions(before: "check +hi")) == ["high"])

        let newThread = CommandCatalog.btw(hasThread: false, models: models)
        #expect(texts(newThread.completions(before: "/")) == ["/stop", "/close", "/btw"])
        #expect(newThread.completions(before: "/merge").isEmpty)
        #expect(newThread.completions(before: "/summarize").isEmpty)
        #expect(newThread.completions(before: "/copy").isEmpty)
        #expect(texts(newThread.completions(before: "why $gpt")) == ["$openai:gpt-5"])
    }

    @Test func conductorCatalogExcludesBtwWhileKeepingPromptTargetCompletions() throws {
        let snapshot = try CommandCatalog.Snapshot(sessionStateJSON: Data(Self.sessionState.utf8))
        let catalog = CommandCatalog(
            snapshot: snapshot,
            excludedCommands: CommandCatalog.conductorExcludedCommands)
        #expect(catalog.find("/btw") == nil)
        #expect(catalog.find("/aside") == nil)
        #expect(catalog.completions(before: "/b").isEmpty)
        #expect(catalog.completions(before: "/btw").isEmpty)
        #expect(catalog.completions(before: "/btw $gpt").isEmpty)
        #expect(catalog.completions(before: "/side +hi").isEmpty)
        // Regular prompt `$model` and `+effort` targets still complete.
        #expect(texts(catalog.completions(before: "explain this $gpt")) == ["$openai:gpt-5"])
        #expect(texts(catalog.completions(before: "why +hi")) == ["high"])
        #expect(catalog.completions(before: "!echo $gpt").isEmpty)
        #expect(catalog.completions(before: "/compact $gpt").isEmpty)

        // Even before `models` has loaded, `+effort` words still complete in Conductor prompts.
        let preModelCatalog = CommandCatalog(
            snapshot: CommandCatalog.Snapshot(commands: snapshot.commands, models: []),
            excludedCommands: CommandCatalog.conductorExcludedCommands)
        #expect(texts(preModelCatalog.completions(before: "why +hi")) == ["high"])
        #expect(preModelCatalog.completions(before: "/btw +hi").isEmpty)
    }

    @Test func saveWithUpdateLastFalsePreservesGlobalLastSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-catalog-last-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(directory: directory)
        let regular = try CommandCatalog.Snapshot(sessionStateJSON: Data(Self.sessionState.utf8))
        #expect(store.save(regular, workspace: "/tmp/regular"))

        var conductorSnapshot = regular
        conductorSnapshot.commands.removeAll { $0.name == "/btw" }
        #expect(store.save(conductorSnapshot, workspace: "/tmp/conductor", updateLast: false))

        // New regular workspaces still inherit `last.json` with `/btw`.
        #expect(store.load(workspace: "/tmp/brand-new")?.commands.contains(where: { $0.name == "/btw" }) == true)
        // Conductor workspace gets its own snapshot and filters out `/btw` even if loaded from `last.json`.
        let preloadedConductor = store.catalog(
            workspace: "/tmp/fresh-conductor",
            excludedCommands: CommandCatalog.conductorExcludedCommands)
        #expect(preloadedConductor.find("/btw") == nil)
    }

    // MARK: Handling

    @Test func handlingMirrorsRunsInTerminal() throws {
        let catalog = try catalog()
        #expect(catalog.handling(for: "/diffs") == .native)
        #expect(catalog.handling(for: "  /switch host-1 ") == .native)
        #expect(catalog.handling(for: "/exit") == .native)
        #expect(catalog.handling(for: "/theme dark") == .terminal)
        #expect(catalog.handling(for: "/stop") == .terminal)
        #expect(catalog.handling(for: "/new fix the build") == .native)
        #expect(catalog.handling(for: "/new") == .session)
        #expect(catalog.handling(for: "/new   ") == .session)
        #expect(catalog.handling(for: "/agents") == .native)
        #expect(catalog.handling(for: "/agents   ") == .native)
        #expect(catalog.handling(for: "/agents off") == .session)
        #expect(catalog.handling(for: "/agents model same") == .session)
        #expect(catalog.handling(for: "/agents status") == .session)
        #expect(catalog.handling(for: "/compact now") == .session)
        #expect(catalog.handling(for: "/unknown") == .session)
        #expect(catalog.handling(for: "") == .session)
    }

    // MARK: Lenient decoding

    @Test func malformedEntriesDropAlone() throws {
        let json = """
        {"commands": [
            {"name": "/ok", "arguments": ["a", 3, null, "b"], "aliases": "nope",
             "argument_descriptions": {"a": "A", "b": 2}, "free_arguments": "yes", "group": 7},
            {"description": "no name"},
            {"name": 5},
            "garbage",
            {"name": "/also"}
         ],
         "arguments": {"/ok": ["x", 1], "/bad": "x", "/null": null},
         "skills": ["/s", false],
         "models": "not a list"}
        """
        let snapshot = try CommandCatalog.Snapshot(sessionStateJSON: Data(json.utf8))
        #expect(snapshot.commands.map(\.name) == ["/ok", "/also"])
        let ok = snapshot.commands[0]
        #expect(ok.arguments == ["a", "b"])
        #expect(ok.aliases.isEmpty)
        #expect(ok.argumentDescriptions == ["a": "A"])
        #expect(!ok.freeArguments)
        #expect(ok.group == "Other")
        #expect(snapshot.arguments == ["/ok": ["x"]])
        #expect(snapshot.skills == ["/s"])
        #expect(snapshot.models.isEmpty)
    }

    // MARK: Snapshots

    @Test func snapshotRoundTripsAndFallsBack() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(directory: directory)
        #expect(store.load(workspace: "/tmp/a") == nil)
        #expect(store.catalog(workspace: "/tmp/a").commands == CommandCatalog.builtInCommands)

        let snapshot = try CommandCatalog.Snapshot(sessionStateJSON: Data(Self.sessionState.utf8))
        #expect(store.save(snapshot, workspace: "/tmp/a"))
        let loaded = try #require(store.load(workspace: "/tmp/a/"))
        #expect(loaded.commands == snapshot.commands)
        #expect(loaded.arguments == snapshot.arguments)
        #expect(loaded.models == snapshot.models)
        #expect(loaded.skills.isEmpty)

        // Another workspace gets the last one saved anywhere, until its own exists.
        #expect(store.load(workspace: "/tmp/b")?.commands == snapshot.commands)
        var other = snapshot
        other.commands = [SlashCommand("/only-b", "b")]
        store.save(other, workspace: "/tmp/b")
        #expect(store.load(workspace: "/tmp/b")?.commands.map(\.name) == ["/only-b"])
        #expect(store.load(workspace: "/tmp/a")?.commands == snapshot.commands)
        #expect(store.load(workspace: "/tmp/new")?.commands.map(\.name) == ["/only-b"])
    }

    @Test func fileNameIsAStableHash() {
        let name = CatalogStore.fileName(for: "/tmp/a")
        #expect(name.count == 64 + 5)
        #expect(name == CatalogStore.fileName(for: "/tmp/a/"))
        // `/tmp` is a link to `/private/tmp`; Python's resolve() names the latter.
        #expect(CatalogStore.fileName(for: "/tmp") == CatalogStore.fileName(for: "/private/tmp"))
        #expect(name != CatalogStore.fileName(for: "/tmp/b"))
    }

    @Test func snapshotDecodesAndPersistsTeamsLeniently() throws {
        let json = """
        {
          "commands": [{"name": "/model", "description": "Switch model"}],
          "models": ["team:duo", "chain:fast", "anthropic:claude-opus-4-6"],
          "teams": [
            {"name": "duo", "lead": "claude:claude-opus-4-6", "worker": "openai-codex:gpt-5.4"},
            {"name": "", "lead": "claude:a", "worker": "openai:b"},
            {"name": "broken"},
            "garbage"
          ]
        }
        """
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let snapshot = try #require(CommandCatalog.Snapshot(sessionState: obj))
        let duo = ModelTeamInfo(name: "duo", lead: "claude:claude-opus-4-6", worker: "openai-codex:gpt-5.4")
        #expect(snapshot.teams == [duo])

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-catalog-teams-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(directory: directory)
        #expect(store.save(snapshot, workspace: "/tmp/team-ws"))
        let loaded = try #require(store.load(workspace: "/tmp/team-ws"))
        #expect(loaded.teams == [duo])
        #expect(loaded.models == ["team:duo", "chain:fast", "anthropic:claude-opus-4-6"])
    }

    @Test func modelCompletionsAndBtwExcludeTeams() {
        let models = ["team:duo", "chain:fast", "anthropic:claude-opus-4-6", "openai:gpt-5"]
        let btw = SlashCommand("/btw", "Side question", aliases: ["/side"], freeArguments: true, models: true)
        let catalog = CommandCatalog(snapshot: .init(commands: [btw], models: models))

        #expect(texts(catalog.completions(before: "check $")) == [
            "$chain:fast", "$anthropic:claude-opus-4-6", "$openai:gpt-5",
        ])
        #expect(catalog.completions(before: "check $team").isEmpty)
        #expect(catalog.completions(before: "/btw $duo").isEmpty)

        let btwCatalog = CommandCatalog.btw(hasThread: true, models: models)
        #expect(btwCatalog.snapshot.models == ["chain:fast", "anthropic:claude-opus-4-6", "openai:gpt-5"])
        #expect(btwCatalog.completions(before: "ask $team").isEmpty)
        #expect(texts(btwCatalog.completions(before: "ask $gpt")) == ["$openai:gpt-5"])
    }

    @Test func theBrowserOffersWhatTheHostSaysMakesSenseNow() {
        let host = SlashCommand("/browser", "", arguments: ["attach", "off"])
        let catalog = CommandCatalog(snapshot: .init(commands: [host], arguments: ["/browser": ["off"]]))
        #expect(texts(catalog.completions(before: "/browser ")) == ["off"])
        #expect(catalog.find("/browser")?.description == CommandCatalog.browserDescription)
        #expect(catalog.handling(for: "/browser") == .native && catalog.handling(for: "/browser off") == .session)
    }
}
