import AppKit
import Foundation
import Testing
@testable import Pcode

/// Which native route each terminal command takes, and the lists the routes show.
struct NativeCommandsTests {
    typealias R = NativeCommands.Route

    @Test @MainActor func delayedComposerCommandFollowsLivePane() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let first = Workspace(ghostty: ghostty)
        let second = Workspace(ghostty: ghostty, sharing: first)
        first.resources.activePresentations = { [weak first, weak second] in [first, second].compactMap { $0 } }
        let root = Paths.normalize("/tmp/commands-\(UUID())")
        let session = ComposerSession(
            directory: root, resumeSessionID: nil, launchHostID: "cafe0000", existingHostID: "cafe0000")
        let pane = SessionPane(composer: session, directory: root, projectPath: root, sessionID: "test")
        defer {
            session.stop()
        }
        first.presentedSpaceID = first.spaceStore.activeSpaceID
        second.presentedSpaceID = first.spaceStore.add(name: "Second").id
        first.resources.panes = [pane]
        second.selected = pane.id
        let target = try #require(first.commandPane(for: session))
        #expect(first.commandPresentation(for: target) === second)
        second.selected = nil
        first.selected = pane.id
        #expect(second.commandPresentation(for: target) === first)
        first.resources.panes = []
        #expect(second.commandPresentation(for: target) == nil)
    }

    /// Every name in `TERMINAL_COMMANDS` (`src/pcode/controller.py`).
    static let terminalCommands = [
        "/help", "/commands", "/config", "/bind", "/unbind", "/quit", "/exit", "/status", "/tools",
        "/diffs", "/links", "/copy", "/paste-image", "/tree", "/agents", "/resume", "/import", "/todo", "/attach", "/switch",
        "/fork", "/restart", "/stop", "/detach", "/show-activity", "/show-tasks", "/autohide-tasks",
        "/show-thinking", "/show-edits", "/show-commands", "/group-tools", "/prompt-style", "/theme", "/syntax",
        "/theme-preview", "/redraw",
    ]

    @Test func everyTerminalCommandHasARoute() {
        for name in Self.terminalCommands {
            #expect(NativeCommands.route(for: name) != nil, "\(name) has no route")
        }
        // ...and the catalog's offered and hidden lists make up the same set.
        let offered = Set(CommandCatalog.builtInCommands.flatMap { [$0.name] + $0.aliases })
        #expect(offered.union(CommandCatalog.hiddenCommands) == Set(Self.terminalCommands))
    }

    @Test func explicitAgentOverviewPromotesOnlyInteractiveSecondaryPanes() {
        let main = UUID(), side = UUID(), peek = UUID()
        func promotes(_ target: UUID) -> Bool {
            Workspace.shouldPromoteForAgentOverview(
                target, selected: main, alongside: [main, side], peeked: peek)
        }
        #expect(promotes(side))
        #expect(promotes(peek))
        #expect(!promotes(main))
        #expect(!promotes(UUID()))
    }

    @Test func sessionCommandsGoToTheHost() {
        for line in ["/model", "/compact now", "/btw what?", "/new", "/new   ", "/usage claude", "/usage all", "/agents off", "/agents model same", "/agents status", "hello", "", "/unknown"] {
            #expect(NativeCommands.route(for: line) == nil, "\(line)")
        }
    }

    @Test func routes() {
        let cases: [(String, R)] = [
            ("/help", .help),
            ("/commands", .help),
            ("/status", .sessionInfo),
            ("/usage", .action(.usage)),
            ("/links", .links),
            ("/copy", .copy),
            ("/quit", .action(.closePane)),
            ("/exit", .action(.closePane)),
            ("/stop", .action(.closePane)),
            ("/paste-image", .action(.pasteImage)),
            ("/diffs", .action(.inspector("changes"))),
            ("/tools", .action(.inspector("commands"))),
            ("/tools failed", .action(.inspector("commands"))),
            ("/tools edits", .action(.inspector("changes"))),
            ("/tree", .action(.tree)),
            ("/agents", .action(.agentOverview)),
            ("/switch", .action(.switchSession(nil))),
            ("/resume", .action(.switchSession(nil))),
            ("/attach", .action(.switchSession(nil))),
            ("/switch ab12cd34", .action(.switchSession("ab12cd34"))),
            ("/resume s-one", .action(.switchSession("s-one"))),
            ("/restart", .action(.restartHost)),
            ("/import", .importSession),
            ("/open-in-claude", .openInClaude),
            ("/config", .action(.settings)),
            ("/config set theme dark", .config(["set", "theme", "dark"])),
            ("/config set prompt 'a b'", .config(["set", "prompt", "a b"])),
            ("/new fix the tests", .action(.newSession(prompt: "fix the tests"))),
            ("  /new   two  words ", .action(.newSession(prompt: "two  words"))),
            ("/fork", .action(.forkSession(prompt: nil))),
            ("/fork   ", .action(.forkSession(prompt: nil))),
            ("/fork try sqlite", .action(.forkSession(prompt: "try sqlite"))),
            ("/todo", .action(.todo(nil))),
            ("/todo   ", .action(.todo(nil))),
            ("/todo fix flaky resize test", .action(.todo("fix flaky resize test"))),
            ("/show-thinking", .thinking(nil)),
            ("/show-thinking on", .thinking(.shown)),
            ("/show-thinking auto", .thinking(.autoCollapsed)),
            ("/show-thinking off", .thinking(.hidden)),
            ("/show-thinking scrollback", .thinking(.shown)),
            ("/group-tools", .groupTools(nil)),
            ("/group-tools off", .groupTools(false)),
            ("/redraw", .ignore),
        ]
        for (line, route) in cases {
            #expect(NativeCommands.route(for: line) == route, "\(line)")
        }
    }

    @Test func unsupportedAndUsage() {
        for line in ["/bind", "/unbind x", "/detach", "/restart all", "/attach -", "/switch -",
                     "/show-activity", "/show-tasks on", "/autohide-tasks", "/show-edits", "/show-commands",
                     "/theme dark", "/syntax monokai", "/theme-preview"] {
            guard case .unsupported = NativeCommands.route(for: line) else {
                Issue.record("\(line) should be unsupported")
                continue
            }
        }
        for line in ["/status now", "/links x", "/tools all", "/restart now", "/group-tools maybe",
                     "/show-thinking loud", "/show-thinking activity-panel", "/quit now"] {
            guard case .usage = NativeCommands.route(for: line) else {
                Issue.record("\(line) should be a usage error")
                continue
            }
        }
    }

    /// The toggle always reaches every thought, and goes back to what was there before.
    @Test func thinkingTogglesBetweenShownAndTheOneBefore() throws {
        let suite = "pcode-thinking-toggle-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = TranscriptPreferences(defaults: defaults)
        #expect(preferences.thinkingBeforeShown == .hidden)

        for before in [ThinkingDisplay.autoCollapsed, .hidden] {
            preferences.changeThinking(from: .shown, to: before)
            #expect(preferences.changeThinking(from: before) == .shown)
            #expect(!preferences.foldThoughts)
            #expect(TranscriptPreferences(defaults: defaults).thinkingBeforeShown == before)
            #expect(preferences.changeThinking(from: .shown) == before)
            #expect(preferences.foldThoughts)
        }

        // Turned off in Settings, it goes back to collapsing.
        preferences.foldThoughts = false
        #expect(preferences.changeThinking(from: .shown) == .autoCollapsed)

        // A transcript goes back to its own, whatever another did since.
        #expect(preferences.changeThinking(from: .shown, before: .hidden) == .hidden)

        // With collapsing off, showing and hiding again leaves it off for the other sessions.
        preferences.foldThoughts = false
        preferences.changeThinking(from: .hidden)
        #expect(preferences.changeThinking(from: .shown, before: .hidden) == .hidden)
        #expect(!preferences.foldThoughts)
    }

    @Test func shellWords() {
        #expect(NativeCommands.shellWords("set  key value") == ["set", "key", "value"])
        #expect(NativeCommands.shellWords(#"set k "a \"b\" c""#) == ["set", "k", #"a "b" c"#])
        #expect(NativeCommands.shellWords("set k 'x y' ''") == ["set", "k", "x y", ""])
        #expect(NativeCommands.shellWords(#"a\ b"#) == ["a b"])
        #expect(NativeCommands.shellWords("   ") == [])
    }

    // MARK: Running through a context

    final class Recorder {
        var actions: [NativeCommands.Action] = []
        var toasts: [String] = []
        var notified: [(String, [Any])] = []
        var presented: [String] = []
        var savedPreferences: [(String, String)] = []
    }

    static func context(
        _ recorder: Recorder,
        state: HostClientState = .init(),
        showThinking: (() -> Bool?)? = nil
    ) -> NativeCommands.Context {
        NativeCommands.Context(
            workspace: "/tmp/w", hostID: "ab12cd34",
            state: { state },
            catalog: { CommandCatalog() },
            transcript: { [] },
            request: { _, _, completion in completion(nil, "offline") },
            notify: { method, args in recorder.notified.append((method, args)) },
            toast: { recorder.toasts.append($0) },
            present: { presentation in
                switch presentation {
                case .sheet(let title, _): recorder.presented.append(title)
                case .picker(let title, _): recorder.presented.append(title)
                case .modelPicker: recorder.presented.append("Choose model")
                }
            },
            perform: { recorder.actions.append($0) },
            showThinking: showThinking ?? { nil },
            savePreference: { key, value in recorder.savedPreferences.append((key, value)) })
    }

    @Test func runDispatches() {
        let recorder = Recorder()
        let context = Self.context(recorder)
        #expect(!NativeCommands.run("/model x", context: context))
        #expect(NativeCommands.run("/tree", context: context))
        #expect(NativeCommands.run("/quit", context: context))
        #expect(recorder.actions == [.tree, .closePane])
        #expect(NativeCommands.run("/help", context: context))
        #expect(NativeCommands.run("/status", context: context))
        #expect(recorder.presented == ["Commands", "Session"])
        #expect(NativeCommands.run("/fork", context: context))
        #expect(NativeCommands.run("/fork try another way", context: context))
        #expect(recorder.actions == [.tree, .closePane, .forkSession(prompt: nil), .forkSession(prompt: "try another way")])
        #expect(NativeCommands.run("/links", context: context))  // nothing to list
        #expect(recorder.toasts.count == 1)
        #expect(recorder.toasts.last == "No links in this conversation yet.")
    }

    @Test @MainActor func showThinkingUpdatesTranscriptAndTogglesFromCurrentVisibility() {
        let folds = TranscriptPreferences.shared.foldThoughts
        defer { TranscriptPreferences.shared.foldThoughts = folds }
        TranscriptPreferences.shared.foldThoughts = true
        var currentShown = true
        let recorder = Recorder()
        let context = Self.context(recorder, showThinking: { currentShown })

        #expect(NativeCommands.run("/show-thinking off", context: context))
        #expect(recorder.actions == [.setThinking(.hidden)])
        #expect(recorder.notified.last?.0 == "set_thinking")
        #expect((recorder.notified.last?.1.first as? String) == "off")
        #expect(recorder.savedPreferences.last?.0 == "show_thinking")
        #expect(recorder.savedPreferences.last?.1 == "off")
        #expect(recorder.toasts.last == "Thinking: off.")

        // Bare `/show-thinking` reads current transcript visibility even when state.thinkingMode is empty.
        currentShown = false
        #expect(NativeCommands.run("/show-thinking", context: context))
        #expect(recorder.actions.last == .setThinking(.shown))
        #expect((recorder.notified.last?.1.first as? String) == "scrollback")
        #expect(!TranscriptPreferences.shared.foldThoughts)
        #expect(recorder.toasts.last == "Thinking: on.")

        // `on` and `auto` both show it; which one is the app's own setting, and hiding keeps it.
        for (argument, folds) in [("on", false), ("auto", true)] {
            #expect(NativeCommands.run("/show-thinking \(argument)", context: context))
            #expect(TranscriptPreferences.shared.foldThoughts == folds)
            #expect(recorder.savedPreferences.last?.1 == "scrollback")
            #expect(recorder.toasts.last == "Thinking: \(argument).")
        }
        #expect(NativeCommands.run("/show-thinking off", context: context))
        #expect(TranscriptPreferences.shared.foldThoughts)
    }

    /// `choose_model` must answer exactly once, however the picker ends.
    @Test func chooseModelAnswersOnce() {
        func run(_ end: (TerminalPicker) -> Void) -> [String?] {
            var answers: [String?] = []
            let recorder = Recorder()
            let picker = NativeCommands.chooseModel(
                values: ["anthropic:a", "openai:b"], providers: [], current: "openai:b",
                context: Self.context(recorder)) { answers.append($0) }
            #expect(recorder.presented == ["Choose model"])
            end(picker)
            picker.cancel()  // As the sheet's own close does afterwards: ignored.
            return answers
        }
        #expect(run { $0.accept() } == ["openai:b"])  // The current model is selected.
        #expect(run { $0.cancel() } == [nil])
        #expect(run { $0.escape() } == [nil])
    }

    @Test func jobIntentShapes() {
        let recorder = Recorder()
        let model = JobsModel(context: Self.context(recorder))
        model.stop("j1")
        model.stop(nil)
        model.watch("j2")
        model.watch(nil)
        #expect(recorder.notified.map(\.0) == ["stop_jobs", "stop_jobs", "watch_job", "watch_job"])
        #expect(recorder.notified[0].1.first as? [String] == ["j1"])
        #expect(recorder.notified[1].1.first is NSNull)
        #expect(recorder.notified[2].1.first as? String == "j2")
        #expect(recorder.notified[3].1.first is NSNull)
        #expect(model.watched == nil)
    }

    @Test func attachTargets() {
        let hosts = [(host: "ab12cd34", session: "s-one"), (host: "ab99ff00", session: "s-two")]
        #expect(NativeCommands.attachTarget("ab99ff00", among: hosts) == .found(1))
        #expect(NativeCommands.attachTarget("s-one", among: hosts) == .found(0))
        #expect(NativeCommands.attachTarget("ab1", among: hosts) == .found(0))
        #expect(NativeCommands.attachTarget("ab", among: hosts) == .ambiguous)
        #expect(NativeCommands.attachTarget("zz", among: hosts) == .none)
        // A saved session has no host id, and an empty one never matches.
        let saved = hosts + [(host: "", session: "s-three")]
        #expect(NativeCommands.attachTarget("s-th", among: saved) == .found(2))
        #expect(NativeCommands.attachTarget("s-t", among: saved) == .ambiguous)
    }

    @Test func readAsidesOpensTheDrawer() {
        let recorder = Recorder()
        NativeCommands.readAsides(context: Self.context(recorder))
        NativeCommands.readAsides(context: Self.context(recorder), thread: "t1")
        #expect(recorder.actions == [.btw(thread: nil), .btw(thread: "t1")])
    }

    // MARK: Lists

    @Test func modelListMirrorsModelUI() throws {
        let list = NativeCommands.modelList(
            ["anthropic:claude-opus-5", "openai:gpt-6"], providers: ["anthropic", "myproxy"], current: "openai:gpt-6")
        let items = try #require(list["items"] as? [[String: Any]])
        #expect(items.map { $0["label"] as? String } == ["Anthropic · claude-opus-5", "OpenAI · gpt-6"])
        #expect(items.map { $0["marker"] as? String } == ["", "current"])
        #expect((items[0]["search"] as? [String]) == ["anthropic:claude-opus-5", "anthropic claude-opus-5"])
        #expect(list["selected"] as? String == "openai:gpt-6")
        let custom = try #require(list["custom"] as? String)
        let anchored = try #require(PickMatch.anchored(custom))
        #expect(PickMatch.fullMatch(anchored, "myproxy:some/model-1"))
        #expect(PickMatch.fullMatch(anchored, "anthropic:claude-x"))
        #expect(!PickMatch.fullMatch(anchored, "nope:model"))
        // The picker decodes it.
        let picker = TerminalPicker()
        var picked: String??
        picker.showLocal(list) { id, _ in picked = id }
        #expect(picker.payload?.items.count == 2)
        picker.cancel()
        #expect(picked == nil)
    }

    @Test func modelFilterPrefersTheCurrentProviderWithoutHidingOtherMatches() {
        let models = ["a:small", "b:large", "b:small", "c:small"]
        let picker = NativeCommands.chooseModel(
            values: models, providers: ["a", "b", "c"], current: "b:large",
            context: Self.context(Recorder())) { _ in }
        defer { picker.cancel() }
        #expect(picker.rows.map(\.id) == models)
        picker.query = "small"
        #expect(picker.rows.map(\.id) == ["b:small", "a:small", "c:small"])
        #expect(picker.current?.id == "b:small")
        picker.query = "c:custom"
        #expect(picker.current?.id == "c:custom")
        picker.query = ""
        #expect(picker.rows.map(\.id) == models)
    }

    @Test func linksAsPcodeFindsThem() {
        let links = NativeCommands.extractLinks(
            "See [the docs](https://example.com/docs). Also https://example.com/a), and (https://w.org/A_(b)).",
            source: "assistant")
        #expect(links.map(\.url) == ["https://example.com/docs", "https://example.com/a", "https://w.org/A_(b)"])
        #expect(links.first?.label == "the docs")

        let messages: [NativeCommands.Message] = [
            .init(role: .user, text: "look at [home](https://h.io) and https://x.io"),
            .init(role: .assistant, text: "Sure: https://h.io again"),
        ]
        let found = NativeCommands.conversationLinks(messages)
        // Latest position wins, the earlier label stays.
        #expect(found.map(\.url) == ["https://x.io", "https://h.io"])
        #expect(found.last?.label == "home")
        #expect(found.last?.source == "assistant")
        let items = NativeCommands.linkList(found)["items"] as? [[String: Any]]
        #expect(items?.first?["id"] as? String == "https://h.io")
        #expect(items?.first?["label"] as? String == "home — https://h.io")
    }

    @Test func copyListNestsCodeBlocks() throws {
        let (list, texts) = NativeCommands.copyList([
            "first answer",
            "Here:\n```swift\nlet a = 1\nlet b = 2\n```\nand\n~~~\nraw\n~~~",
        ])
        let items = try #require(list["items"] as? [[String: Any]])
        #expect(items.map { $0["id"] as? String } == ["r1", "r1c0", "r1c1", "r0"])
        #expect(items.map { $0["depth"] as? Int } == [0, 1, 1, 0])
        #expect(texts["r1c0"] == "let a = 1\nlet b = 2")
        #expect(texts["r1c1"] == "raw")
        #expect(texts["r0"] == "first answer")
    }

    @Test func copyListExtractsQuotesWithoutMarkersAndUnwrapsSoftBreaks() throws {
        let response = """
        Two things:

        - Report it and paste:
          > SAML login fails for
          > **all** users.
          lazy continuation

        ```bash
        zed schema read
        ```

        > outer
        > > nested
        """
        let (list, texts) = NativeCommands.copyList([response])
        let items = try #require(list["items"] as? [[String: Any]])
        #expect(items.map { $0["id"] as? String } == ["r0", "r0q0", "r0c0", "r0q1"])
        #expect(items.map { $0["detail"] as? String } == ["response 1", "quote", "code (bash)", "quote"])
        #expect(items.map { $0["depth"] as? Int } == [0, 1, 1, 1])
        #expect(texts["r0q0"] == "SAML login fails for **all** users. lazy continuation")
        #expect(texts["r0c0"] == "zed schema read")
        #expect(texts["r0q1"] == "outer\n> nested")
        #expect(texts["r0"]?.contains("SAML login fails for **all** users. lazy continuation") == true)

        // Whitespace-only responses are skipped.
        let (blankList, blankTexts) = NativeCommands.copyList(["   \n", "real answer"])
        let blankItems = try #require(blankList["items"] as? [[String: Any]])
        #expect(blankItems.map { $0["id"] as? String } == ["r1"])
        #expect(blankTexts["r1"] == "real answer")
    }

    @Test func helpGroupsKeepCatalogOrder() {
        let catalog = CommandCatalog(snapshot: .init(commands: [
            SlashCommand("/model", "Switch model", group: "Model"),
            SlashCommand("/review", "Skill", group: "Skills"),
        ]))
        let groups = NativeCommands.helpGroups(catalog)
        #expect(groups.map(\.name) == ["App", "Inspect", "Session", "Display", "Model", "Skills"])
        #expect(groups.first?.commands.first?.name == "/help")
        #expect(groups.flatMap(\.commands).count == catalog.commands.count)
    }

    @Test func sessionRows() {
        var state = HostClientState()
        state.model = "anthropic:claude"
        state.sessionID = "s1"
        let rows = NativeCommands.sessionRows(state: state, hostID: "ab12cd34")
        #expect(rows.map(\.label) == ["Host", "Model", "Session"])
        let overview = NativeCommands.overviewRows([["Model", "x"], ["Context", "12%"], ["bad"], 3])
        #expect(overview == [.init(label: "Model", value: "x"), .init(label: "Context", value: "12%")])
    }

    @Test func jobsFromPeek() {
        let peek: [String: Any] = ["jobs": [
            ["id": "j1", "command": "make", "purpose": "building", "adopted": false],
            ["command": "no id"],
        ]]
        #expect(NativeCommands.jobs(fromPeek: peek) == [.init(id: "j1", command: "make", purpose: "building")])
        #expect(NativeCommands.jobs(fromPeek: nil).isEmpty)
    }

    @Test func savePreferenceKeepsOtherKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-prefs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"theme": "dark"}"#.utf8).write(to: url)
        NativeCommands.savePreference("show_thinking", "off", url: url)
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        #expect(saved == ["theme": "dark", "show_thinking": "off"])
    }

    @Test func messagesFromTranscriptRows() {
        let rows = [
            TranscriptItem(id: "p", payload: .prompt(label: "›", text: "hi", isSide: false), spacingAfter: 0),
            TranscriptItem(id: "s", payload: .prompt(label: "btw", text: "side", isSide: true), spacingAfter: 0),
            TranscriptItem(id: "a", payload: .answerActions(copyMarkdown: "hello"), spacingAfter: 0),
        ]
        #expect(NativeCommands.messages(rows) == [.init(role: .user, text: "hi"), .init(role: .assistant, text: "hello")])
    }

    @Test func messagesFromAnswersEndingInProse() {
        let rows = [
            TranscriptItem(id: "p", payload: .prompt(label: "", text: "hi", isSide: false), spacingAfter: 0),
            // A block mid-answer has no copy button; only the answer's last row does.
            TranscriptItem(
                id: "m1", payload: .prose(markdown: "a", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 0),
            TranscriptItem(
                id: "m2",
                payload: .prose(markdown: "b", referenceDefinitions: "", copyMarkdown: "a\n\nb", showCopyButton: true),
                spacingAfter: 0),
        ]
        #expect(NativeCommands.messages(rows) == [.init(role: .user, text: "hi"), .init(role: .assistant, text: "a\n\nb")])
    }

    @Test func modelProvidersListAndPickerTextHandleTeams() throws {
        let models = ["team:duo", "chain:fast", "anthropic:claude-opus-4-6", "openai-codex:gpt-5.4"]
        let withTeams = NativeCommands.modelProviders(models, includeTeams: true)
        #expect(withTeams.contains("team"))
        #expect(withTeams.contains("chain"))

        let withoutTeams = NativeCommands.modelProviders(models, includeTeams: false)
        #expect(!withoutTeams.contains("team"))
        #expect(withoutTeams.contains("chain"))

        // Custom pattern matches team: only when included in providers.
        let patternWith = try #require(PickMatch.anchored(NativeCommands.customModelPattern(withTeams)))
        #expect(PickMatch.fullMatch(patternWith, "team:custom"))
        let patternWithout = try #require(PickMatch.anchored(NativeCommands.customModelPattern(withoutTeams)))
        #expect(!PickMatch.fullMatch(patternWithout, "team:custom"))

        let duo = ModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )
        let list = NativeCommands.modelList(
            ["team:duo", "team:mystery", "anthropic:claude-opus-4-6"],
            providers: withTeams,
            current: "team:duo",
            teams: [duo]
        )
        let items = try #require(list["items"] as? [[String: Any]])
        #expect(items[0]["label"] as? String == "Team · duo")
        #expect(items[0]["detail"] as? String == "claude:claude-opus-4-6 → openai-codex:gpt-5.4")
        #expect(items[0]["marker"] as? String == "current")
        #expect((items[0]["search"] as? [String]) == [
            "team:duo", "team duo", "claude:claude-opus-4-6", "openai-codex:gpt-5.4",
        ])
        #expect(items[1]["label"] as? String == "Team · mystery")
        #expect(items[1]["detail"] as? String == "Model team")
        #expect(items[1]["marker"] as? String == "")
        #expect(list["selected"] as? String == "team:duo")

        // Native picker row text for known, fallback, and custom team entries.
        let knownRow = TerminalPicker.Row(
            id: "team:duo", label: "Team · duo",
            detail: "claude:claude-opus-4-6 → openai-codex:gpt-5.4", marker: "current", guide: "", confirm: "")
        let knownText = NativePickerView.modelText(knownRow)
        #expect(knownText.title == "duo")
        #expect(knownText.subtitle == "Team · claude-opus-4-6 → gpt-5.4")

        let chainWorkerRow = TerminalPicker.Row(
            id: "team:chained", label: "Team · chained",
            detail: "claude:claude-opus-4-6 → chain:fast", marker: "", guide: "", confirm: "")
        #expect(NativePickerView.modelText(chainWorkerRow).subtitle == "Team · claude-opus-4-6 → chain:fast")

        let fallbackDetailRow = TerminalPicker.Row(
            id: "team:mystery", label: "Team · mystery", detail: "Model team", marker: "", guide: "", confirm: "")
        #expect(NativePickerView.modelText(fallbackDetailRow).subtitle == "Model team")

        let emptyDetailRow = TerminalPicker.Row(
            id: "team:mystery", label: "Team · mystery", detail: "", marker: "", guide: "", confirm: "")
        let emptyDetailText = NativePickerView.modelText(emptyDetailRow)
        #expect(emptyDetailText.title == "mystery")
        #expect(emptyDetailText.subtitle == "Model team")

        let customRow = TerminalPicker.Row(
            id: "team:custom", label: "team:custom", detail: "", marker: TerminalPicker.customMarker, guide: "", confirm: "")
        let customText = NativePickerView.modelText(customRow)
        #expect(customText.title == "custom")
        #expect(customText.subtitle == "Custom team")
    }

    @Test func sessionRowsIncludesTeamAfterModel() {
        var state = HostClientState()
        state.model = "claude:claude-opus-4-6"
        state.team = ModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )
        state.effort = "high"
        state.sessionID = "s1"

        let rows = NativeCommands.sessionRows(state: state, hostID: "ab12cd34")
        #expect(rows.map(\.label) == ["Host", "Model", "Team", "Effort", "Session"])
        #expect(rows[2].value == "team:duo: claude:claude-opus-4-6 → openai-codex:gpt-5.4")
    }

    @Test func linksRoutesWebURLThroughOpenWebLink() throws {
        var opened: [URL] = []
        var presentedPicker: TerminalPicker?
        let ctx = NativeCommands.Context(
            workspace: "/tmp/demo",
            hostID: nil,
            state: { .init() },
            catalog: { .init(snapshot: .init()) },
            transcript: { [.init(role: .assistant, text: "See https://example.com/docs for details.")] },
            request: { _, _, _ in },
            notify: { _, _ in },
            toast: { _ in },
            present: { presentation in
                if case .picker(_, let picker) = presentation { presentedPicker = picker }
            },
            perform: { _ in },
            openLink: { url in
                opened.append(url)
                return true
            }
        )
        #expect(NativeCommands.run("/links", context: ctx))
        let picker = try #require(presentedPicker)
        picker.accept()
        #expect(opened == [URL(string: "https://example.com/docs")!])
    }
}
