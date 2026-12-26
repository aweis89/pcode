import Combine
import Foundation

/// One AI provider as `pcode --profile-auth providers` describes it for a profile
/// (`src/pcode/provider_setup.py`, which owns the list and what each one needs).
struct ProviderInfo: Decodable, Equatable, Identifiable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case subscription, api, cloud, local
    }

    struct Field: Decodable, Equatable, Identifiable, Sendable {
        let name: String
        let label: String
        let secret: Bool
        let required: Bool
        let placeholder: String
        /// `profile`, `environment` (the shell, which wins), or nil when unset.
        let source: String?

        var id: String { name }
    }

    /// What the row's main button does.
    enum Action: Equatable {
        case install(URL)
        case signIn
        case enterValues
    }

    let id: String
    let label: String
    let kind: Kind
    let summary: String
    let connected: Bool
    let detail: String
    let canDisconnect: Bool
    let signIn: Bool
    let installUrl: String?
    let keyUrl: String?
    let starterModel: String?
    let fields: [Field]

    var action: Action {
        if let installUrl, let url = URL(string: installUrl) { return .install(url) }
        return signIn ? .signIn : .enterValues
    }

    /// Saved values can be replaced here, unless the shell environment set one and would win.
    var canEditValues: Bool {
        !fields.isEmpty && !fields.contains { $0.source == "environment" }
    }

    func matches(_ query: String) -> Bool {
        let terms = PickMatch.terms(query)
        let text = "\(label) \(id) \(summary)".lowercased()
        return terms.allSatisfy { text.contains($0.lowercased()) }
    }
}

struct ProviderSnapshot: Decodable, Equatable, Sendable {
    /// What new sessions start on: `provider:model`, `team:NAME`, `auto`, or nil when unset.
    var defaultModel: String?
    let providers: [ProviderInfo]

    var connected: [ProviderInfo] { providers.filter(\.connected) }

    /// The default model's provider when it is known but not connected, so new sessions would fail.
    var disconnectedDefault: ProviderInfo? {
        guard let head = defaultModel?.split(separator: ":").first?.split(separator: "@").first else { return nil }
        return providers.first { $0.id == head && !$0.connected }
    }

    static func parse(_ stdout: String) -> ProviderSnapshot? {
        ProfileStore.decodeLastJSONLine(ProviderSnapshot.self, from: stdout)
    }
}

/// Which AI providers each profile has connected, and connecting more: shared by
/// Settings > Providers and first-run setup.
@MainActor
final class ProviderStore: ObservableObject {
    static let shared = ProviderStore()

    struct SignIn: Equatable {
        let profileID: UUID
        let provider: String
        var message = "Opening your browser…"
        /// The sign-in page gives a code to paste back (Antigravity).
        var needsCode = false
    }

    struct Failure: Equatable {
        let profileID: UUID
        let provider: String
        let message: String
    }

    @Published private(set) var snapshots: [UUID: ProviderSnapshot] = [:]
    @Published private(set) var loading: Set<UUID> = []
    /// Why the provider list itself could not be read.
    @Published private(set) var loadErrors: [UUID: String] = [:]
    @Published private(set) var activeSignIn: SignIn?
    /// The last sign-in or disconnect that failed, shown under its row.
    @Published private(set) var failure: Failure?
    /// The profile Settings > Providers edits, so other panes can open it on theirs.
    @Published var selectedProfileID = Profile.defaultID

    private let runner: CLIRunner
    private var refreshGeneration: [UUID: Int] = [:]
    private var signInGeneration = 0
    private var signInProcess: Process?
    private var signInInput: Pipe?
    private var profileDeletion: AnyCancellable?
    private static let queue = DispatchQueue(label: "pcode.providers.mutations", qos: .userInitiated)

    init(runner: @escaping CLIRunner = { ProfileStore.runPcodeCLI($0, stdin: $1) }) {
        self.runner = runner
        profileDeletion = NotificationCenter.default
            .publisher(for: ProfileStore.profileWillBeDeletedNotification)
            .compactMap { $0.userInfo?["profileID"] as? UUID }
            .sink { [weak self] id in MainActor.assumeIsolated { self?.forget(id) } }
    }

    private func forget(_ id: UUID) {
        if activeSignIn?.profileID == id { cancelSignIn() }
        if failure?.profileID == id { failure = nil }
        if selectedProfileID == id { selectedProfileID = Profile.defaultID }
        refreshGeneration[id, default: 0] += 1
        loading.remove(id)
        snapshots[id] = nil
        loadErrors[id] = nil
    }

    // MARK: - Status

    /// Reload what `profileID` has connected. Only the newest refresh's result is kept.
    @discardableResult
    func refresh(_ profileID: UUID) -> Task<Void, Never> {
        refreshGeneration[profileID, default: 0] += 1
        let generation = refreshGeneration[profileID]
        loading.insert(profileID)
        return Task { @MainActor [weak self] in
            guard let output = await self?.run(["providers"], profileID: profileID),
                  let self, self.refreshGeneration[profileID] == generation else { return }
            self.loading.remove(profileID)
            if output.status == 0, let snapshot = ProviderSnapshot.parse(output.stdout) {
                self.snapshots[profileID] = snapshot
                self.loadErrors[profileID] = nil
            } else {
                self.loadErrors[profileID] = output.errorMessage ?? "Could not check your providers."
            }
        }
    }

    private func run(
        _ action: [String], profileID: UUID, stdin: Data? = nil, on queue: DispatchQueue = .global(qos: .userInitiated)
    ) async -> CLIOutput {
        let args = ["--profile-auth"] + action + ["--profile", profileID.uuidString]
        let runner = runner
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: runner(args, stdin)) }
        }
    }

    /// Runs one change after any before it, reloads, and returns the CLI's error if it failed.
    private func change(_ action: [String], profileID: UUID, stdin: Data? = nil) async -> String? {
        let output = await run(action, profileID: profileID, stdin: stdin, on: Self.queue)
        guard output.status == 0 else { return output.errorMessage ?? "That didn't work. Try again." }
        await refresh(profileID).value
        return nil
    }

    // MARK: - Keys and other values

    /// Check and save `values` (variable name to value). The secret goes over stdin only.
    func connect(_ provider: String, values: [String: String], profileID: UUID) async -> String? {
        failure = nil
        guard let data = try? JSONSerialization.data(withJSONObject: values) else { return "Could not read those values." }
        return await change(["provider-connect", provider], profileID: profileID, stdin: data)
    }

    /// Remove a login or saved key from `profileID`.
    @discardableResult
    func disconnect(_ provider: ProviderInfo, profileID: UUID) -> Task<Void, Never> {
        failure = nil
        let action = provider.fields.isEmpty ? "logout" : "provider-disconnect"
        return Task { @MainActor in
            if let message = await change([action, provider.id], profileID: profileID) {
                failure = Failure(profileID: profileID, provider: provider.id, message: message)
            }
        }
    }

    /// Start new sessions in `profileID` on `model`.
    func setDefaultModel(_ model: String, profileID: UUID) async -> String? {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = await run(["provider-default", model], profileID: profileID, on: Self.queue)
        guard output.status == 0 else { return output.errorMessage ?? "Could not save that model." }
        // Nothing else changed, so don't wait seconds for every provider to be checked again.
        snapshots[profileID]?.defaultModel = model
        return nil
    }

    // MARK: - Browser sign-in

    func signIn(_ provider: String, profileID: UUID) {
        cancelSignIn()
        let generation = signInGeneration
        activeSignIn = SignIn(profileID: profileID, provider: provider)
        failure = nil
        ProfileStore.runStreamingCLI(
            ["--profile-auth", "login", provider, "--profile", profileID.uuidString],
            register: { [weak self] process, input in
                guard let self, self.signInGeneration == generation else { return false }
                self.signInProcess = process
                self.signInInput = input
                return true
            },
            onLines: { [weak self] lines in
                guard let self, self.signInGeneration == generation else { return }
                for line in lines { self.signInPrinted(line) }
            },
            onExit: { [weak self] status, errorText in
                guard let self, self.signInGeneration == generation else { return }
                self.endSignIn()
                if status != 0 {
                    let fallback = status == ProfileStore.launchFailedStatus
                        ? "Could not start sign-in." : "Sign-in did not complete."
                    self.failure = Failure(
                        profileID: profileID, provider: provider,
                        message: errorText.isEmpty ? fallback : errorText)
                }
                self.refresh(profileID)
            }
        )
    }

    /// One line of the login command's output.
    private func signInPrinted(_ line: String) {
        if line == "PCODE_NEEDS_CODE" {
            activeSignIn?.needsCode = true
            activeSignIn?.message = "Paste the code from your browser to finish."
        } else {
            activeSignIn?.message = line
        }
    }

    func submitCode(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let input = signInInput else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data((trimmed + "\n").utf8))
        try? input.fileHandleForWriting.close()
        activeSignIn?.needsCode = false
        activeSignIn?.message = "Finishing sign-in…"
    }

    func cancelSignIn() {
        signInGeneration += 1
        if let process = signInProcess, process.isRunning { process.terminate() }
        endSignIn()
    }

    private func endSignIn() {
        signInProcess = nil
        signInInput = nil
        activeSignIn = nil
    }
}
