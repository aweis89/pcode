import Combine
import CryptoKit
import Foundation

// Filter-list subscriptions for the browser's content blocker: downloads EasyList-family
// lists, caches them on disk, refreshes them when stale, and builds the merged rule source
// (bundled rules + enabled lists + custom rules) that `PCodeBrowserContentBlocker` compiles.

// MARK: - Lists

enum PCodeBrowserFilterList: String, CaseIterable, Identifiable, Sendable {
    case easyList = "easylist"
    case easyPrivacy = "easyprivacy"
    case cookieNotices = "easylist-cookies"

    var id: String { rawValue }

    /// Lists subscribed on first run. Cookie-notice hiding is opt-in: WebKit can only hide a
    /// banner, not undo the scroll lock some sites add with it.
    static let enabledByDefault: [PCodeBrowserFilterList] = [.easyList, .easyPrivacy]

    var title: String {
        switch self {
        case .easyList: "EasyList"
        case .easyPrivacy: "EasyPrivacy"
        case .cookieNotices: "EasyList Cookie Notices"
        }
    }

    var detail: String {
        switch self {
        case .easyList: "Blocks ads and hides empty ad slots on most sites."
        case .easyPrivacy: "Blocks tracking scripts, pixels and analytics."
        case .cookieNotices: "Hides cookie-consent banners. A few sites stay scroll-locked after their banner is hidden."
        }
    }

    var url: URL {
        switch self {
        case .easyList: URL(string: "https://easylist.to/easylist/easylist.txt")!
        case .easyPrivacy: URL(string: "https://easylist.to/easylist/easyprivacy.txt")!
        // The canonical fanboy.co.uk host is unreliable; uBlock Origin mirrors the same list.
        case .cookieNotices: URL(string: "https://ublockorigin.github.io/uAssets/thirdparties/easylist-cookies.txt")!
        }
    }
}

// MARK: - Store

/// Downloads and caches filter lists and tells the content blocker when its inputs change.
@MainActor
final class PCodeBrowserFilterListStore: ObservableObject {
    static let shared = PCodeBrowserFilterListStore(
        directory: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? defaultDirectory
            : FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-filter-lists-tests-\(ProcessInfo.processInfo.processIdentifier)"),
        autoRefresh: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    )

    /// Lists older than this are re-downloaded (EasyList's own `Expires` is 4 days).
    static let maxAge: TimeInterval = 4 * 24 * 60 * 60
    /// How often to check for stale lists while the app runs.
    static let checkInterval: TimeInterval = 6 * 60 * 60

    nonisolated static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.pcode.terminal")
            .appendingPathComponent("browser-filter-lists")
    }

    struct Status: Equatable {
        var lastUpdated: Date?
        var isUpdating = false
        var error: String?
    }

    let directory: URL
    @Published private(set) var status: [PCodeBrowserFilterList: Status] = [:]
    /// Set when the merged rules failed to compile and the built-in rules are in use.
    @Published private(set) var compileError: String?

    private let fetch: @Sendable (URL) async throws -> Data
    private let now: () -> Date
    private let autoRefresh: Bool
    private weak var blocker: PCodeBrowserContentBlocker?
    private weak var settings: PCodeBrowserSettingsStore?
    private var cancellables: Set<AnyCancellable> = []
    nonisolated(unsafe) private var refreshLoop: Task<Void, Never>?

    deinit {
        refreshLoop?.cancel()
    }

    init(
        directory: URL = PCodeBrowserFilterListStore.defaultDirectory,
        autoRefresh: Bool = true,
        now: @escaping () -> Date = Date.init,
        fetch: @escaping @Sendable (URL) async throws -> Data = PCodeBrowserFilterListStore.download
    ) {
        self.directory = directory
        self.autoRefresh = autoRefresh
        self.now = now
        self.fetch = fetch
        for list in PCodeBrowserFilterList.allCases {
            status[list] = Status(lastUpdated: Self.modificationDate(of: fileURL(for: list)))
        }
    }

    func fileURL(for list: PCodeBrowserFilterList) -> URL {
        directory.appendingPathComponent("\(list.rawValue).txt")
    }

    /// Wires this store to `blocker`: recompiles when subscriptions or custom rules change,
    /// downloads missing or stale lists, and keeps checking while the app runs.
    func attach(to blocker: PCodeBrowserContentBlocker, settings: PCodeBrowserSettingsStore) {
        cancellables.removeAll()
        refreshLoop?.cancel()
        refreshLoop = nil
        self.blocker?.onLoadFinished = nil
        self.blocker = blocker
        self.settings = settings
        blocker.onLoadFinished = { [weak self] error in
            self?.compileError = error
        }
        settings.$settings
            .map(\.contentBlocking)
            .removeDuplicates { RuleInputs($0) == RuleInputs($1) }
            .dropFirst()
            .sink { [weak self, weak blocker] next in
                MainActor.assumeIsolated {
                    blocker?.reload()
                    self?.refreshStale(for: next)
                }
            }
            .store(in: &cancellables)
        guard autoRefresh else { return }
        refreshLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let store = self {
                    store.refreshStale()
                } else {
                    break
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.checkInterval * 1_000_000_000))
            }
        }
    }

    /// The settings that change the compiled rules (not the allowlist or on/off switch,
    /// which only decide where the list is attached).
    private struct RuleInputs: Equatable {
        let enabled: Bool
        let lists: [String]
        let customRules: String

        init(_ policy: PCodeBrowserContentBlocking) {
            enabled = policy.enabled
            lists = policy.enabledFilterLists
            customRules = policy.customRules
        }
    }

    /// Downloads subscribed lists that are missing or older than `maxAge`.
    func refreshStale() {
        guard let policy = settings?.contentBlocking else { return }
        refreshStale(for: policy)
    }

    private func refreshStale(for policy: PCodeBrowserContentBlocking) {
        guard policy.enabled else { return }
        let stale = policy.filterLists.filter { list in
            guard let status = status[list], !status.isUpdating else { return false }
            guard let updated = status.lastUpdated else { return true }
            return now().timeIntervalSince(updated) > Self.maxAge
        }
        guard !stale.isEmpty else { return }
        Task { await update(stale) }
    }

    /// Downloads `lists` now, then recompiles if any changed.
    func updateNow(_ lists: [PCodeBrowserFilterList]) {
        Task { await update(lists) }
    }

    /// Downloads each list, replacing its cached copy when the download looks like a filter
    /// list. Returns whether any cached list changed.
    @discardableResult
    func update(_ lists: [PCodeBrowserFilterList]) async -> Bool {
        var seen: Set<PCodeBrowserFilterList> = []
        let pending = lists.filter { seen.insert($0).inserted && status[$0]?.isUpdating != true }
        for list in pending {
            status[list, default: Status()].isUpdating = true
        }
        var changed = false
        await withTaskGroup(of: (PCodeBrowserFilterList, Result<Bool, Error>).self) { group in
            for list in pending {
                let fetch = self.fetch
                let destination = fileURL(for: list)
                let directory = self.directory
                group.addTask {
                    do {
                        let data = try await fetch(list.url)
                        return (list, .success(try Self.store(data, at: destination, in: directory)))
                    } catch {
                        return (list, .failure(error))
                    }
                }
            }
            for await (list, result) in group {
                var entry = status[list, default: Status()]
                entry.isUpdating = false
                switch result {
                case .success(let didChange):
                    entry.lastUpdated = now()
                    entry.error = nil
                    changed = changed || didChange
                case .failure(let error):
                    entry.error = error.localizedDescription
                }
                status[list] = entry
            }
        }
        if changed {
            blocker?.reload()
        }
        return changed
    }

    // MARK: Rule Source

    /// The rule source for `policy`: bundled rules plus the cached copies of its subscribed
    /// lists and its custom rules, falling back to the bundled rules alone if those fail to
    /// compile. File reads, hashing and conversion all happen off the main actor.
    func ruleSource(for policy: PCodeBrowserContentBlocking) -> PCodeBrowserContentRuleSource {
        let files = policy.filterLists.map { fileURL(for: $0) }
        let customRules = policy.customRules
        let bundled = PCodeBrowserContentRuleSource.Prepared(
            identifier: PCodeBrowserContentBlocker.defaultIdentifier,
            json: { PCodeBrowserContentBlockingRules.json }
        )
        return PCodeBrowserContentRuleSource(
            prepare: {
                let texts = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
                let trimmedCustom = customRules.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !texts.isEmpty || !trimmedCustom.isEmpty else { return bundled }
                return PCodeBrowserContentRuleSource.Prepared(
                    identifier: Self.identifier(lists: texts, customRules: trimmedCustom),
                    json: {
                        let lists = texts.map { PCodeBrowserFilterRuleConverter.convert($0) }
                        let custom = PCodeBrowserFilterRuleConverter.convert(trimmedCustom, bareHostsAsDomains: true)
                        return PCodeBrowserContentBlockingRules.encode(
                            PCodeBrowserContentBlockingRules.assembledRules(lists: lists, custom: custom))
                    }
                )
            },
            fallback: bundled
        )
    }

    /// A store identifier that changes whenever any input to the merged rules does.
    nonisolated static func identifier(lists: [String], customRules: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("converter-\(PCodeBrowserFilterRuleConverter.version)\n".utf8))
        hasher.update(data: Data(PCodeBrowserContentBlockingRules.json.utf8))
        for text in lists + [customRules] {
            hasher.update(data: Data("\n--\(text.utf8.count)--\n".utf8))
            hasher.update(data: Data(text.utf8))
        }
        let digest = hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(PCodeBrowserContentBlocker.defaultIdentifier).\(digest)"
    }

    // MARK: Files & Network

    struct InvalidListError: LocalizedError {
        var errorDescription: String? { "The download wasn't a filter list." }
    }

    nonisolated static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// Writes `data` to `destination` if it looks like an Adblock Plus filter list. Returns
    /// whether the file's contents changed.
    nonisolated static func store(_ data: Data, at destination: URL, in directory: URL) throws -> Bool {
        guard let text = String(data: data, encoding: .utf8), isFilterList(text) else {
            throw InvalidListError()
        }
        let existing = try? Data(contentsOf: destination)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if existing == data {
            // Touch so the list counts as fresh without recompiling.
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
            return false
        }
        try data.write(to: destination, options: .atomic)
        return true
    }

    /// Filter lists start with an `[Adblock Plus ...]` header or a `! Title:` comment;
    /// anything else (a captive portal page, an error body) is rejected.
    nonisolated static func isFilterList(_ text: String) -> Bool {
        let head = text.prefix(2_048)
        return head.hasPrefix("[Adblock") || head.contains("! Title:")
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
