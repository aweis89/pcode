import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeProfilesTests {
    @Test func normalizeKeepsDefaultFirstAndPrunesDanglingOverrides() {
        let workID = UUID()
        let missingID = UUID()
        let config = PCodeProfilesConfig(
            profiles: [
                PCodeProfile(id: workID, name: "Work", directories: ["~/work"]),
                PCodeProfile(id: workID, name: "Duplicate"),
            ],
            projectOverrides: [
                "/tmp/a": workID,
                "/tmp/b": missingID,
            ]
        )
        #expect(config.profiles.first?.id == PCodeProfile.defaultID)
        #expect(config.profiles.map(\.id) == [PCodeProfile.defaultID, workID])
        #expect(config.projectOverrides == ["/tmp/a": workID])
    }

    @Test func directoryResolutionUsesDeepestMatchAndComponentBoundaries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-profiles-test-\(UUID().uuidString)", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        let workOSS = work.appendingPathComponent("oss", isDirectory: true)
        let workshop = root.appendingPathComponent("workshop", isDirectory: true)
        let repoWork = work.appendingPathComponent("api", isDirectory: true)
        let repoOSS = workOSS.appendingPathComponent("tool", isDirectory: true)
        let repoOptOut = work.appendingPathComponent("personal", isDirectory: true)
        for dir in [repoWork, repoOSS, workshop, repoOptOut] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let workID = UUID()
        let ossID = UUID()
        let config = PCodeProfilesConfig(
            profiles: [
                .defaultProfile,
                PCodeProfile(id: workID, name: "Work", directories: [work.path]),
                PCodeProfile(id: ossID, name: "OSS", directories: [workOSS.path]),
            ],
            projectOverrides: [repoOptOut.path: PCodeProfile.defaultID]
        )

        let rWork = config.resolve(forPath: repoWork.path)
        #expect(rWork.profile.id == workID)
        #expect(rWork.source == .directory(work.path))

        let rOSS = config.resolve(forPath: repoOSS.path)
        #expect(rOSS.profile.id == ossID)
        #expect(rOSS.source == .directory(workOSS.path))

        // Component boundary: `workshop` must NOT match `work`.
        let rWorkshop = config.resolve(forPath: workshop.path)
        #expect(rWorkshop.profile.isDefault)
        #expect(rWorkshop.source == .default)

        // Explicit override to Default beats parent `work` directory.
        let rOptOut = config.resolve(forPath: repoOptOut.path)
        #expect(rOptOut.profile.isDefault)
        #expect(rOptOut.source == .override)
        #expect(config.inheritedProfile(forPath: repoOptOut.path).profile.id == workID)
    }

    @Test func storePersistsAndGeneratesEnvironment() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-profile-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("profiles.json")
        var deleted: [UUID] = []
        let store = PCodeProfileStore(fileURL: fileURL, configDirURL: dir, onDelete: { deleted.append($0) })

        let work = store.addProfile(name: "Work")
        store.addDirectory(dir.appendingPathComponent("work").path, to: work.id)
        store.setAllowAgent(false, forProfile: work.id)

        let env = store.environment(for: work)
        #expect(env["PCODE_PROFILE_ID"] == work.id.uuidString)
        #expect(env["PCODE_PROFILE_NAME"] == "Work")
        #expect(env["CLAUDE_CONFIG_DIR"]?.hasSuffix("\(work.id.uuidString.lowercased())/claude") == true)
        #expect(env["PCODE_CODEX_CREDENTIALS_FILE"]?.hasSuffix("\(work.id.uuidString.lowercased())/codex-credentials.json") == true)
        #expect(env["CODEX_HOME"]?.hasSuffix("\(work.id.uuidString.lowercased())/codex") == true)
        #expect(env["PCODE_ANTIGRAVITY_APP_DATA_DIR"]?.hasSuffix("\(work.id.uuidString.lowercased())/antigravity") == true)
        #expect(env["PCODE_MCP_CREDENTIALS_FILE"]?.hasSuffix("\(work.id.uuidString.lowercased())/mcp-credentials.json") == true)
        // Every per-profile credential var is also scrubbed from inherited environments.
        let credentialKeys = Set(env.keys).subtracting(["PCODE_PROFILE_ID", "PCODE_PROFILE_NAME"])
        #expect(credentialKeys == Set(PCodeProfileStore.credentialEnvKeys))

        let defaultEnv = store.environment(for: .defaultProfile)
        #expect(defaultEnv["CLAUDE_CONFIG_DIR"] == nil)
        #expect(defaultEnv["PCODE_CODEX_CREDENTIALS_FILE"] == nil)
        #expect(defaultEnv["PCODE_MCP_CREDENTIALS_FILE"] == nil)

        // Reload from disk and verify JSON round-trip.
        let reloaded = PCodeProfileStore(fileURL: fileURL, configDirURL: dir, onDelete: { _ in })
        #expect(reloaded.profile(id: work.id)?.name == "Work")
        #expect(reloaded.profile(id: work.id)?.allowAgent == false)
        #expect(reloaded.profile(id: work.id)?.directories.count == 1)

        // Deleting removes profile and triggers cleanup hook.
        store.deleteProfile(work.id)
        #expect(store.profile(id: work.id) == nil)
        #expect(deleted == [work.id])
    }

    @Test func parsesMCPStatusAfterProgressLines() throws {
        let stdout = """
        warming up
        {"profile_id":"x","profile_name":"Work","is_default":false,"config_path":"/c/mcp.json","error":null,"servers":[{"name":"linear","transport":"http","url":"https://mcp.linear.app/mcp","oauth":true,"signed_in":false,"default_on":true,"default_source":"profile","description":"Issues"},{"name":"fs","transport":"stdio","url":null,"oauth":false,"signed_in":null,"default_on":false,"default_source":"global","description":null}]}
        """
        let status = try #require(PCodeProfileStore.parseMCPStatusJSON(stdout))
        #expect(status.configPath == "/c/mcp.json")
        #expect(status.error == nil)
        #expect(status.servers.map(\.name) == ["linear", "fs"])
        let linear = status.servers[0]
        #expect(linear.oauth && linear.signedIn == false && linear.defaultOn)
        #expect(linear.defaultIsProfileOverride)
        #expect(linear.description == "Issues")
        let fs = status.servers[1]
        #expect(fs.signedIn == nil && fs.url == nil && !fs.defaultIsProfileOverride)
        #expect(PCodeProfileStore.parseMCPStatusJSON("not json") == nil)
    }

    @Test func parsesEnvListNamesOnly() throws {
        let vars = try #require(PCodeProfileStore.parseEnvListJSON(
            #"{"profile_id":"x","profile_name":"W","vars":[{"name":"GITHUB_TOKEN","shell":true},{"name":"OPENAI_API_KEY","shell":false}]}"#
        ))
        #expect(vars == [
            PCodeProfileEnvVar(name: "GITHUB_TOKEN", shell: true),
            PCodeProfileEnvVar(name: "OPENAI_API_KEY", shell: false),
        ])
    }

    @Test func validatesNames() {
        #expect(PCodeProfileStore.isValidMCPServerName("linear-2_x"))
        #expect(!PCodeProfileStore.isValidMCPServerName("2linear"))
        #expect(!PCodeProfileStore.isValidMCPServerName("has space"))
        #expect(!PCodeProfileStore.isValidMCPServerName("a" + String(repeating: "b", count: 32)))
        #expect(!PCodeProfileStore.isValidMCPServerName("ok\n"))
        #expect(PCodeProfileStore.isValidEnvVarName("_TOKEN1"))
        #expect(!PCodeProfileStore.isValidEnvVarName("1TOKEN"))
        #expect(!PCodeProfileStore.isValidEnvVarName("A-B"))
        #expect(!PCodeProfileStore.isValidEnvVarName("A\n"))
    }

    @Test func mcpCommandsFollowCLIContract() async throws {
        let cli = FakeProfileCLI()
        let store = PCodeProfileStore(fileURL: nil, configDirURL: FileManager.default.temporaryDirectory,
                                      cliRunner: cli.run, onDelete: { _ in })
        let work = store.addProfile(name: "Work")
        let id = work.id.uuidString
        cli.respond(to: "mcp-status", stdout: #"{"config_path":"/c/mcp.json","error":null,"servers":[{"name":"linear","transport":"http","url":"https://x","oauth":true,"signed_in":true,"default_on":false,"default_source":"global","description":null}]}"#)

        await store.refreshMCPStatus(for: work.id).value
        #expect(store.mcpStatusByProfile[work.id]?.servers.first?.signedIn == true)
        #expect(!store.loadingMCPProfiles.contains(work.id))
        #expect(cli.calls.last?.args == ["--profile-auth", "mcp-status", "--profile", id])

        _ = await store.setMCPDefault(nil, server: "linear", profileID: work.id).value
        #expect(cli.calls.contains { $0.args == ["--profile-auth", "mcp-default", "linear", "inherit", "--profile", id] })
        _ = await store.setMCPDefault(true, server: "linear", profileID: work.id).value
        #expect(cli.calls.contains { $0.args == ["--profile-auth", "mcp-default", "linear", "on", "--profile", id] })

        let addError = await store.addMCPServer(
            name: "linear", url: "https://x", oauth: true, clientID: " cid ",
            clientSecretVar: "LINEAR_SECRET", description: "", profileID: work.id)
        #expect(addError == nil)
        #expect(cli.calls.contains {
            $0.args == ["--profile-auth", "mcp-add", "linear", "https://x", "--oauth", "--client-id=cid",
                        "--client-secret-var=LINEAR_SECRET", "--profile", id]
        })
        // Free text that looks like a flag stays one argument with its own flag.
        _ = await store.addMCPServer(
            name: "docs", url: "https://y", oauth: false, clientID: nil,
            clientSecretVar: nil, description: "--profile=X", profileID: work.id)
        #expect(cli.calls.contains {
            $0.args == ["--profile-auth", "mcp-add", "docs", "https://y", "--description=--profile=X", "--profile", id]
        })

        cli.respond(to: "mcp-remove", stdout: "", stderr: "Traceback\nerror: no server named 'nope'\n", status: 2)
        let removeError = await store.removeMCPServer("nope", profileID: work.id).value
        #expect(removeError == "error: no server named 'nope'")
        // The follow-up refresh succeeds but must not clear the command's error.
        #expect(store.mcpErrorByProfile[work.id] == "error: no server named 'nope'")
    }

    @Test func envSecretsGoOnlyThroughStdin() async throws {
        let cli = FakeProfileCLI()
        let store = PCodeProfileStore(fileURL: nil, configDirURL: FileManager.default.temporaryDirectory,
                                      cliRunner: cli.run, onDelete: { _ in })
        let work = store.addProfile(name: "Work")
        let id = work.id.uuidString
        cli.respond(to: "env-list", stdout: #"{"vars":[{"name":"GITHUB_TOKEN","shell":false}]}"#)

        let error = await store.setEnvVar(name: "GITHUB_TOKEN", value: "s3cr3t-value", shell: true, profileID: work.id)
        #expect(error == nil)
        let set = try #require(cli.calls.first { $0.args.contains("env-set") })
        #expect(set.args == ["--profile-auth", "env-set", "GITHUB_TOKEN", "--shell", "--profile", id])
        _ = await store.setEnvVar(name: "GITHUB_TOKEN", value: "v2", shell: false, profileID: work.id)
        #expect(cli.calls.contains { $0.args == ["--profile-auth", "env-set", "GITHUB_TOKEN", "--no-shell", "--profile", id] })
        #expect(set.stdin == Data("s3cr3t-value".utf8))
        #expect(!cli.calls.contains { $0.args.contains { $0.contains("s3cr3t") } })
        #expect(store.envVarsByProfile[work.id] == [PCodeProfileEnvVar(name: "GITHUB_TOKEN", shell: false)])

        _ = await store.setEnvVarShellVisible(true, name: "GITHUB_TOKEN", profileID: work.id).value
        #expect(cli.calls.contains { $0.args == ["--profile-auth", "env-shell", "GITHUB_TOKEN", "on", "--profile", id] })
        _ = await store.unsetEnvVar("GITHUB_TOKEN", profileID: work.id).value
        #expect(cli.calls.contains { $0.args == ["--profile-auth", "env-unset", "GITHUB_TOKEN", "--profile", id] })
        #expect(cli.calls.filter { $0.stdin != nil }.count == 2)  // The two env-set calls.
    }

    @Test func runSubprocessPipesStdinAndClosesIt() {
        let output = PCodeProfileStore.runSubprocess(command: "/bin/cat", env: [:], stdin: Data("abc\n".utf8), timeout: 10)
        #expect(output.status == 0)
        #expect(output.stdout == "abc\n")
        let noInput = PCodeProfileStore.runSubprocess(command: "/bin/cat", env: [:], timeout: 10)
        #expect(noInput.stdout.isEmpty)
    }

    @Test func browserSettingsUsesUnifiedProfileStoreForDirectoryDefaults() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-unified-browser-\(UUID().uuidString)", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let repo = workDir.appendingPathComponent("service", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let profileStore = PCodeProfileStore(fileURL: nil, configDirURL: root, onDelete: { _ in })
        var browserDeleted: [UUID] = []
        let scratch = PCodeScratchDefaults("profiles")
        defer { scratch.remove() }
        let browserStore = PCodeBrowserSettingsStore(
            defaults: scratch.defaults,
            profileStore: profileStore,
            profileDeleted: { browserDeleted.append($0) }
        )

        let work = profileStore.addProfile(name: "Work")
        profileStore.addDirectory(workDir.path, to: work.id)

        // Browser defaults to the repo's unified profile automatically.
        #expect(browserStore.defaultProfile(forProject: repo.path).id == work.id)
        #expect(browserStore.profiles.contains { $0.id == work.id })

        var notifiedID: UUID?
        let token = NotificationCenter.default.addObserver(
            forName: PCodeBrowserSettingsStore.profileWillBeDeletedNotification,
            object: browserStore,
            queue: nil
        ) { note in
            notifiedID = note.userInfo?["profileID"] as? UUID
        }
        defer { NotificationCenter.default.removeObserver(token) }

        profileStore.deleteProfile(work.id)
        #expect(notifiedID == work.id)
        #expect(browserDeleted == [work.id])
        #expect(browserStore.defaultProfile(forProject: repo.path).isDefault)
    }

    @Test func fallbackModelsPersistReorderValidateAndLoadCatalog() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-fallbacks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("profiles.json")
        let cli = FakeProfileCLI()
        let store = PCodeProfileStore(
            fileURL: fileURL,
            configDirURL: dir,
            cliRunner: cli.run,
            onDelete: { _ in }
        )

        // Validation rules match Python.
        #expect(PCodeProfileStore.isValidFallbackSpec("claude:claude-opus-4-6"))
        #expect(PCodeProfileStore.isValidFallbackSpec("antigravity:gemini-4-neon"))
        #expect(PCodeProfileStore.isValidFallbackSpec("openai-codex:gpt-5.4"))
        #expect(PCodeProfileStore.isValidFallbackSpec("openai-codex@work:gpt-5.4"))
        #expect(PCodeProfileStore.isValidFallbackSpec("openai-codex@*:gpt-5.4"))
        #expect(PCodeProfileStore.isValidFallbackSpec("chain:work-backup"))
        #expect(!PCodeProfileStore.isValidFallbackSpec(""))
        #expect(!PCodeProfileStore.isValidFallbackSpec("not-a-model"))
        #expect(!PCodeProfileStore.isValidFallbackSpec("claude:"))
        #expect(!PCodeProfileStore.isValidFallbackSpec("chain:"))
        #expect(!PCodeProfileStore.isValidFallbackSpec("claude:opus 4"))
        #expect(!PCodeProfileStore.isValidFallbackSpec("claud:claude-opus-4-6"))
        #expect(!PCodeProfileStore.isValidFallbackSpec("https://example.com"))

        let work = store.addProfile(name: "Work")
        store.addFallbackModel("claude:claude-opus-4-6", to: work.id)
        store.addFallbackModel("antigravity:gemini-4-neon", to: work.id)
        store.addFallbackModel("openai-codex:gpt-5.4", to: work.id)
        // Duplicates and invalid specs are ignored.
        store.addFallbackModel("claude:claude-opus-4-6", to: work.id)
        store.addFallbackModel("invalid", to: work.id)
        #expect(store.profile(id: work.id)?.fallbackModels == [
            "claude:claude-opus-4-6",
            "antigravity:gemini-4-neon",
            "openai-codex:gpt-5.4",
        ])

        // Move up & down.
        store.moveFallbackModel(at: 2, by: -1, in: work.id)
        #expect(store.profile(id: work.id)?.fallbackModels == [
            "claude:claude-opus-4-6",
            "openai-codex:gpt-5.4",
            "antigravity:gemini-4-neon",
        ])
        // Out-of-bounds move is a no-op.
        store.moveFallbackModel(at: 0, by: -1, in: work.id)
        #expect(store.profile(id: work.id)?.fallbackModels.first == "claude:claude-opus-4-6")

        // Round-trip through profiles.json.
        let reloaded = PCodeProfileStore(fileURL: fileURL, configDirURL: dir, onDelete: { _ in })
        #expect(reloaded.profile(id: work.id)?.fallbackModels == [
            "claude:claude-opus-4-6",
            "openai-codex:gpt-5.4",
            "antigravity:gemini-4-neon",
        ])

        // Remove entry.
        store.removeFallbackModel("openai-codex:gpt-5.4", from: work.id)
        #expect(store.profile(id: work.id)?.fallbackModels == [
            "claude:claude-opus-4-6",
            "antigravity:gemini-4-neon",
        ])

        // Refresh fallback catalog via `--profile-auth fallback-catalog`.
        cli.respond(
            to: "fallback-catalog",
            stdout: #"{"profile_id":"x","profile_name":"Work","chains":[{"name":"fast","members":["claude:claude-opus-4-6","antigravity:gemini-4-neon"]}],"models":["claude:claude-opus-4-6","antigravity:gemini-4-neon","openai-codex:gpt-5.4"],"providers":{"claude":"Claude Code","antigravity":"Antigravity","openai-codex":"OpenAI Codex"}}"#
        )
        await store.refreshFallbackCatalog(for: work.id).value
        let catalog = try #require(store.fallbackCatalogByProfile[work.id])
        #expect(catalog.chains.map(\.spec) == ["chain:fast"])
        #expect(catalog.models == [
            "claude:claude-opus-4-6",
            "antigravity:gemini-4-neon",
            "openai-codex:gpt-5.4",
        ])
        #expect(cli.calls.last?.args == ["--profile-auth", "fallback-catalog", "--profile", work.id.uuidString])

        let chainDisplay = PCodeProfileStore.formatFallbackDisplay("chain:fast", catalog: catalog)
        #expect(chainDisplay.isChain)
        #expect(chainDisplay.title == "chain:fast")
        #expect(chainDisplay.subtitle == "claude:claude-opus-4-6 → antigravity:gemini-4-neon")

        let modelDisplay = PCodeProfileStore.formatFallbackDisplay("antigravity:gemini-4-neon", catalog: catalog)
        #expect(!modelDisplay.isChain)
        #expect(modelDisplay.title == "gemini-4-neon")
        #expect(modelDisplay.subtitle == "Antigravity")

        // Cross-process safety: an external CLI edit to profiles.json (e.g. `/chain backup set`)
        // is preserved when Swift mutates another field on the same profile.
        let external = PCodeProfilesConfig(profiles: [
            .defaultProfile,
            PCodeProfile(
                id: work.id,
                name: "Work",
                directories: [],
                allowAgent: true,
                fallbackModels: ["openai-codex:gpt-5.4"]
            ),
        ])
        let encoder = JSONEncoder()
        try encoder.encode(external).write(to: fileURL, options: .atomic)
        store.setAllowAgent(false, forProfile: work.id)
        #expect(store.profile(id: work.id)?.allowAgent == false)
        #expect(store.profile(id: work.id)?.fallbackModels == ["openai-codex:gpt-5.4"])

        // Lossy decoding: a non-string entry in fallback_models is skipped without dropping the profile.
        let mixedJSON = """
        {"profiles":[{"id":"\(PCodeProfile.defaultID.uuidString)","name":"Default","directories":[],"allow_agent":true,"fallback_models":["claude:claude-opus-4-6",123,null]}],"project_overrides":{}}
        """
        let decoded = try JSONDecoder().decode(PCodeProfilesConfig.self, from: Data(mixedJSON.utf8))
        #expect(decoded.defaultProfile.fallbackModels == ["claude:claude-opus-4-6"])
    }

    @Test func fallbackCatalogDecodesTeamsWhenPresentAndDefaultsToEmpty() throws {
        // Older pcode: no "teams" key.
        let old = try #require(PCodeProfileStore.parseFallbackCatalogJSON(
            #"{"chains":[],"models":["claude:claude-opus-4-6"],"providers":{"claude":"Claude Code"}}"#
        ))
        #expect(old.teams.isEmpty)
        #expect(old.models == ["claude:claude-opus-4-6"])

        let current = try #require(PCodeProfileStore.parseFallbackCatalogJSON(
            #"{"chains":[{"name":"fast","members":["claude:claude-opus-4-6"]}],"models":[],"providers":{},"teams":[{"name":"duo","lead":"claude:claude-opus-4-6","worker":"chain:fast"}]}"#
        ))
        #expect(current.teams == [
            PCodeModelTeamInfo(name: "duo", lead: "claude:claude-opus-4-6", worker: "chain:fast"),
        ])
        #expect(current.teams.first?.spec == "team:duo")
    }

    @Test func teamNamesAndMembersValidate() {
        #expect(PCodeProfileStore.isValidTeamName("duo"))
        #expect(PCodeProfileStore.isValidTeamName("9-lives_2"))
        #expect(PCodeProfileStore.isValidTeamName(String(repeating: "a", count: 64)))
        #expect(!PCodeProfileStore.isValidTeamName(""))
        #expect(!PCodeProfileStore.isValidTeamName("-lead"))
        #expect(!PCodeProfileStore.isValidTeamName("_lead"))
        #expect(!PCodeProfileStore.isValidTeamName("my team"))
        #expect(!PCodeProfileStore.isValidTeamName("a.b"))
        #expect(!PCodeProfileStore.isValidTeamName(String(repeating: "a", count: 65)))

        // Teams are neither team members nor rate-limit backups.
        #expect(!PCodeProfileStore.isValidFallbackSpec("team:duo"))
        #expect(!PCodeProfileStore.isValidFallbackSpec("team:duo", knownProviders: ["team", "claude"]))
        #expect(PCodeProfileStore.isValidFallbackSpec("chain:fast"))
        #expect(PCodeProfileStore.isValidFallbackSpec("openai-codex@*:gpt-5.4"))
    }

    @Test func addFallbackModelRejectsTeams() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-teams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PCodeProfileStore(
            fileURL: dir.appendingPathComponent("profiles.json"),
            configDirURL: dir,
            cliRunner: FakeProfileCLI().run,
            onDelete: { _ in }
        )
        let work = store.addProfile(name: "Work")
        store.addFallbackModel("team:duo", to: work.id)
        #expect(store.profile(id: work.id)?.fallbackModels == [])
    }

    @Test func formatsTeamDisplay() {
        let team = PCodeModelTeamInfo(name: "duo", lead: "claude:claude-opus-4-6", worker: "chain:fast")
        let display = PCodeProfileStore.formatTeamDisplay(team)
        #expect(display.title == "team:duo")
        #expect(display.subtitle == "claude:claude-opus-4-6 → chain:fast")
    }

    @Test func teamCommandsFollowCLIContractAndRefreshCatalog() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-teams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = FakeProfileCLI()
        let store = PCodeProfileStore(
            fileURL: dir.appendingPathComponent("profiles.json"),
            configDirURL: dir,
            cliRunner: cli.run,
            onDelete: { _ in }
        )
        let work = store.addProfile(name: "Work")
        let suffix = ["--profile", work.id.uuidString]

        cli.respond(
            to: "fallback-catalog",
            stdout: #"{"chains":[],"models":[],"providers":{},"teams":[{"name":"duo","lead":"claude:claude-opus-4-6","worker":"openai-codex:gpt-5.4"}]}"#
        )
        let saveError = await store.saveTeam(
            name: "duo", lead: "claude:claude-opus-4-6", worker: "openai-codex:gpt-5.4", profileID: work.id
        ).value
        #expect(saveError == nil)
        #expect(cli.calls.map(\.args) == [
            ["--profile-auth", "team-save", "duo", "claude:claude-opus-4-6", "openai-codex:gpt-5.4"] + suffix,
            ["--profile-auth", "fallback-catalog"] + suffix,
        ])
        #expect(store.fallbackCatalogByProfile[work.id]?.teams.map(\.name) == ["duo"])
        #expect(store.teamErrorByProfile[work.id] == nil)

        // Failure surfaces the CLI's last stderr line and still refreshes.
        cli.respond(to: "team-remove", stdout: "", stderr: "Error: no team named 'nope'\n", status: 1)
        let removeError = await store.removeTeam("nope", profileID: work.id).value
        #expect(removeError == "Error: no team named 'nope'")
        #expect(store.teamErrorByProfile[work.id] == "Error: no team named 'nope'")
        #expect(cli.calls.suffix(2).map(\.args) == [
            ["--profile-auth", "team-remove", "nope"] + suffix,
            ["--profile-auth", "fallback-catalog"] + suffix,
        ])

        store.clearTeamError(for: work.id)
        #expect(store.teamErrorByProfile[work.id] == nil)

        // Sheet saves (`recordError: false`) return the error inline without flashing teamErrorByProfile.
        cli.respond(to: "team-save", stdout: "", stderr: "Error: invalid worker\n", status: 1)
        let inlineError = await store.saveTeam(
            name: "bad", lead: "claude:claude-opus-4-6", worker: "bad:model", profileID: work.id, recordError: false
        ).value
        #expect(inlineError == "Error: invalid worker")
        #expect(store.teamErrorByProfile[work.id] == nil)

        // Saving in one profile syncs the global team list into other already-cached profiles.
        let defaultID = PCodeProfile.defaultID
        cli.respond(
            to: "fallback-catalog",
            stdout: #"{"chains":[],"models":["openai:gpt-5"],"providers":{},"teams":[]}"#
        )
        await store.refreshFallbackCatalog(for: defaultID).value
        #expect(store.fallbackCatalogByProfile[defaultID]?.teams.isEmpty == true)
        cli.respond(to: "team-save", stdout: "", stderr: "", status: 0)
        cli.respond(
            to: "fallback-catalog",
            stdout: #"{"chains":[],"models":[],"providers":{},"teams":[{"name":"synced","lead":"claude:claude-opus-4-6","worker":"openai-codex:gpt-5.4"}]}"#
        )
        let syncErr = await store.saveTeam(
            name: "synced", lead: "claude:claude-opus-4-6", worker: "openai-codex:gpt-5.4", profileID: work.id
        ).value
        #expect(syncErr == nil)
        #expect(store.fallbackCatalogByProfile[defaultID]?.teams.map(\.name) == ["synced"])
    }

    @Test func modelTeamHelpersDecodeShortWorkerAndLoadFromDisk() throws {
        let duo = PCodeModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )
        // Codable + Hashable round-trip.
        let encoded = try JSONEncoder().encode(duo)
        let decoded = try JSONDecoder().decode(PCodeModelTeamInfo.self, from: encoded)
        #expect(decoded == duo)
        #expect(Set([duo, decoded]).count == 1)

        // shortWorker matches Python's toolbar formatting.
        #expect(duo.shortWorker == "gpt-5.4")
        #expect(PCodeModelTeamInfo(name: "a", lead: "claude:x", worker: "openai-codex@work:gpt-5.4").shortWorker == "gpt-5.4")
        #expect(PCodeModelTeamInfo(name: "b", lead: "claude:x", worker: "chain:fast").shortWorker == "chain:fast")
        #expect(PCodeModelTeamInfo(name: "c", lead: "claude:x", worker: "bedrock:us.anthropic.claude-3:0").shortWorker == "us.anthropic.claude-3:0")
        #expect(PCodeModelTeamInfo(name: "d", lead: "claude:x", worker: "plain").shortWorker == "plain")

        // JSONSerialization decode / decodeList.
        #expect(PCodeModelTeamInfo.decode([
            "name": "duo",
            "lead": "claude:claude-opus-4-6",
            "worker": "openai-codex:gpt-5.4",
        ]) == duo)
        #expect(PCodeModelTeamInfo.decode(NSNull()) == nil)
        #expect(PCodeModelTeamInfo.decode(["name": "", "lead": "claude:a", "worker": "openai:b"]) == nil)
        #expect(PCodeModelTeamInfo.decode(["name": "duo", "lead": "claude:a"]) == nil)

        let list = PCodeModelTeamInfo.decodeList([
            ["name": "duo", "lead": "claude:a", "worker": "openai:b"],
            ["name": "", "lead": "claude:a", "worker": "openai:b"],
            "not-a-dict",
            ["name": "fast", "lead": "anthropic:a", "worker": "chain:cheap"],
        ])
        #expect(list.map(\.name) == ["duo", "fast"])

        // Disk loader: absent -> nil from IfPresent, [] from loadTeamsFromDisk.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-teams-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(PCodeModelTeamInfo.loadTeamsFromDiskIfPresent(configDir: dir) == nil)
        #expect(PCodeModelTeamInfo.loadTeamsFromDisk(configDir: dir).isEmpty)

        // Present empty file -> empty array (non-nil, authoritative).
        let teamsURL = dir.appendingPathComponent("teams.json")
        try Data(#"{"version": 1, "teams": {}}"#.utf8).write(to: teamsURL)
        #expect(PCodeModelTeamInfo.loadTeamsFromDiskIfPresent(configDir: dir) == [])

        // Sorted by name, skipping malformed entries (bad name, team-as-member, unknown provider, missing fields).
        let payload = """
        {
          "version": 1,
          "teams": {
            "zebra": {"lead": "claude:claude-opus-4-6", "worker": "chain:fast"},
            "alpha": {"lead": "openai:gpt-5", "worker": "anthropic:claude-haiku-4-5"},
            "-bad": {"lead": "openai:gpt-5", "worker": "openai:gpt-5"},
            "nested": {"lead": "team:alpha", "worker": "openai:gpt-5"},
            "unknown-provider": {"lead": "bogus:model", "worker": "openai:gpt-5"},
            "missing": {"lead": "openai:gpt-5"},
            "not-a-dict": "oops"
          }
        }
        """
        try Data(payload.utf8).write(to: teamsURL)
        let loaded = PCodeModelTeamInfo.loadTeamsFromDisk(configDir: dir)
        #expect(loaded == [
            PCodeModelTeamInfo(name: "alpha", lead: "openai:gpt-5", worker: "anthropic:claude-haiku-4-5"),
            PCodeModelTeamInfo(name: "zebra", lead: "claude:claude-opus-4-6", worker: "chain:fast"),
        ])
    }
}

/// Records `pcode` CLI calls and answers them by action name (args[1]).
private final class FakeProfileCLI: @unchecked Sendable {
    struct Call {
        let args: [String]
        let stdin: Data?
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var responses: [String: PCodeCLIOutput] = [:]

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func respond(to action: String, stdout: String, stderr: String = "", status: Int32 = 0) {
        lock.lock()
        responses[action] = PCodeCLIOutput(stdout: stdout, stderr: stderr, status: status)
        lock.unlock()
    }

    var run: PCodeCLIRunner {
        { [self] args, stdin in
            lock.lock()
            defer { lock.unlock() }
            recorded.append(Call(args: args, stdin: stdin))
            let action = args.count > 1 ? args[1] : ""
            return responses[action] ?? PCodeCLIOutput(stdout: "", stderr: "", status: 0)
        }
    }
}
