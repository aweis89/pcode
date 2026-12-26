import Combine
import Foundation
import Testing
@testable import Pcode

@MainActor
struct ProviderStoreTests {
    private static let snapshot = """
        {"profile_id":"x","default_model":null,"providers":[
        {"id":"claude","label":"Claude","kind":"subscription","summary":"Use your plan","connected":false,
        "detail":"Not signed in","can_disconnect":false,"sign_in":true,"install_url":null,"key_url":null,
        "starter_model":null,"fields":[]},
        {"id":"grok","label":"Grok Build","kind":"subscription","summary":"","connected":false,
        "detail":"Grok Build CLI not installed","can_disconnect":false,"sign_in":false,
        "install_url":"https://docs.grok.com/build","key_url":null,"starter_model":null,"fields":[]},
        {"id":"openai","label":"OpenAI","kind":"api","summary":"GPT models","connected":true,"detail":"Connected",
        "can_disconnect":true,"sign_in":false,"install_url":null,"key_url":"https://platform.openai.com/api-keys",
        "starter_model":"openai:gpt-6.3-astra","fields":[{"name":"OPENAI_API_KEY","label":"API key","secret":true,
        "required":true,"placeholder":"","source":"profile"}]}]}
        """.replacingOccurrences(of: "\n", with: "")

    private final class CLI: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [(args: [String], stdin: Data?)] = []
        private let failing: String?

        init(failing: String? = nil) { self.failing = failing }

        var calls: [(args: [String], stdin: Data?)] { lock.withLock { recorded } }

        func run(_ args: [String], _ stdin: Data?) -> CLIOutput {
            lock.withLock { recorded.append((args, stdin)) }
            if args[1] == failing { return CLIOutput(stdout: "", stderr: "OpenAI rejected this key.", status: 1) }
            return CLIOutput(stdout: args[1] == "providers" ? ProviderStoreTests.snapshot : "", stderr: "", status: 0)
        }
    }

    private let id = Profile.defaultID

    @Test func eachProviderOffersTheStepItNeeds() throws {
        let snapshot = try #require(ProviderSnapshot.parse("noise\n" + Self.snapshot))
        #expect(snapshot.defaultModel == nil)
        #expect(snapshot.connected.map(\.id) == ["openai"])
        #expect(snapshot.providers[0].action == .signIn)
        #expect(snapshot.providers[1].action == .install(try #require(URL(string: "https://docs.grok.com/build"))))
        #expect(snapshot.providers[2].action == .enterValues)
        #expect(snapshot.providers[2].canEditValues)
        #expect(snapshot.providers[2].matches("gpt OPEN"))
        #expect(!snapshot.providers[2].matches("claude"))
        #expect(ProviderSnapshot.parse("not json") == nil)
    }

    @Test func warnsOnlyWhenTheDefaultModelsProviderIsKnownAndDisconnected() throws {
        var snapshot = try #require(ProviderSnapshot.parse(Self.snapshot))
        #expect(snapshot.disconnectedDefault == nil)
        for (model, expected) in [
            ("claude:claude-opus-5-6", "claude"), ("claude@work:x", "claude"),
            ("openai:gpt-6.3-astra", nil), ("auto", nil), ("team:duo", nil),
        ] as [(String, String?)] {
            snapshot.defaultModel = model
            #expect(snapshot.disconnectedDefault?.id == expected, "\(model)")
        }
    }

    @Test func connectingSendsTheKeyOnStdinOnlyThenReloads() async throws {
        let cli = CLI()
        let store = ProviderStore(runner: cli.run)
        #expect(await store.connect("openai", values: ["OPENAI_API_KEY": "sk-secret"], profileID: id) == nil)
        let calls = cli.calls
        #expect(calls.map(\.args) == [
            ["--profile-auth", "provider-connect", "openai", "--profile", id.uuidString],
            ["--profile-auth", "providers", "--profile", id.uuidString],
        ])
        let sent = try JSONDecoder().decode([String: String].self, from: try #require(calls[0].stdin))
        #expect(sent == ["OPENAI_API_KEY": "sk-secret"])
        #expect(!calls.flatMap(\.args).contains { $0.contains("sk-secret") })
        #expect(store.snapshots[id]?.connected.count == 1)
        #expect(store.loading.isEmpty)
    }

    @Test func aRejectedKeyIsReportedAndNothingReloads() async {
        let cli = CLI(failing: "provider-connect")
        let store = ProviderStore(runner: cli.run)
        let error = await store.connect("openai", values: ["OPENAI_API_KEY": "bad"], profileID: id)
        #expect(error == "OpenAI rejected this key.")
        #expect(cli.calls.count == 1)
    }

    @Test func disconnectingSignsOutOfPlansAndRemovesKeys() async throws {
        let cli = CLI()
        let store = ProviderStore(runner: cli.run)
        let providers = try #require(ProviderSnapshot.parse(Self.snapshot)).providers
        await store.disconnect(providers[0], profileID: id).value
        await store.disconnect(providers[2], profileID: id).value
        let changes = cli.calls.map(\.args).filter { $0[1] != "providers" }.map { Array($0[1...2]) }
        #expect(changes == [["logout", "claude"], ["provider-disconnect", "openai"]])
    }

    @Test func deletingAProfileForgetsItsProviders() async {
        let store = ProviderStore(runner: CLI().run)
        let work = UUID()
        store.selectedProfileID = work
        await store.refresh(work).value
        #expect(store.snapshots[work] != nil)
        NotificationCenter.default.post(
            name: ProfileStore.profileWillBeDeletedNotification, object: nil, userInfo: ["profileID": work])
        #expect(store.snapshots[work] == nil)
        #expect(store.selectedProfileID == Profile.defaultID)
    }

    // MARK: First run

    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        let suite = "ProviderSetupTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    @Test func setupShowsOnlyWithoutADefaultModelAndStaysSkipped() async throws {
        try await withDefaults { defaults in
            let store = ProviderStore(runner: CLI().run)
            let choices: [[String: Any]] = [["model": "claude:x"], ["team": "duo"], ["auto_model": "on"]]
            for saved in choices {
                let setup = ProviderSetup(store: store, defaults: defaults, preferences: { saved })
                #expect(!setup.isPresented)
            }
            let fresh = ProviderSetup(store: store, defaults: defaults, preferences: { ["model": " ", "auto_model": "off"] })
            #expect(fresh.isPresented)
            fresh.skip()
            #expect(!fresh.isPresented)
            let relaunched = ProviderSetup(store: store, defaults: defaults, preferences: { [:] })
            #expect(!relaunched.isPresented)
            #expect(!relaunched.hasDefaultModel, "the launcher still offers setup")
        }
    }

    /// Saving the first model must not close setup before its last step.
    @Test func connectingAProviderKeepsSetupOpenUntilItIsFinished() async throws {
        try await withDefaults { defaults in
            let connected = Self.snapshot.replacingOccurrences(
                of: #""default_model":null"#, with: #""default_model":"openai:gpt-6.3-astra""#)
            let store = ProviderStore(runner: { _, _ in CLIOutput(stdout: connected, stderr: "", status: 0) })
            let setup = ProviderSetup(store: store, defaults: defaults, preferences: { [:] })
            await store.refresh(id).value
            #expect(setup.hasDefaultModel)
            #expect(setup.isPresented)
            setup.finish()
            #expect(!setup.isPresented)
        }
    }
}
