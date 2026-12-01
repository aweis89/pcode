import AppKit
import CodeEditSourceEditor
import Darwin
import Foundation
import LanguageServerProtocol

/// A document's running server, synced to the editor's text: what a request needs.
struct PCodeLSPDocumentContext {
    let client: PCodeLSPClient
    let uri: DocumentUri
    /// The text the server now has (and positions refer to).
    let text: String
}

/// Language servers for one Files tab (owned by `PCodeInspectorFilesStore`).
///
/// Starts one `PCodeLSPClient` per (server, project root) the first time a file of that
/// language opens, keeps open buffers in sync with it (`didOpen`/`didChange`/`didSave`/
/// `didClose`), restarts a crashed server on next use with backoff, and serves
/// jump-to-definition. Requests are async and never block the main thread.
@MainActor
final class PCodeLSPManager: ObservableObject {
    static let maxCrashes = 3

    /// Per-language status, keyed by `PCodeLSPServerConfig.id`; absent until a file of
    /// that language opens.
    @Published private(set) var statuses: [String: PCodeLSPServerStatus] = [:]
    /// Per-(server, project root) status so multi-root workspaces don't clobber each other.
    @Published private(set) var statusesByKey: [PCodeLSPServerKey: PCodeLSPServerStatus] = [:]
    private(set) var registry: PCodeLSPRegistry

    /// Opens a file at a 1-based line (set by the store to its `openFile`).
    var openLocation: ((_ path: String, _ line: Int) -> Void)?

    var debounceInterval: TimeInterval = 0.15
    /// How long a "not installed" verdict stands before the next use (opening a file, the
    /// app becoming active) looks for the server again, so installing one needs no restart.
    var recheckInterval: TimeInterval = 10

    private var sessionDirectory: String
    private let environment: PCodeLSPEnvironment
    let folderTrust: PCodeFolderTrust

    private struct Slot {
        var client: PCodeLSPClient?
        var isStarting = false
        var generation = 0
        var crashCount = 0
        var nextRetry = Date.distantPast
        /// Not installed / disabled, or crashed too often: don't try again until
        /// `reloadRegistry()`.
        var isDisabled = false
        /// When the server was found missing; such a slot is retried after
        /// `recheckInterval`, unlike one that crashed too often.
        var notInstalledSince: Date?
        var saveIncludesText = false
        var startedAt = Date.distantPast
        var triggerCharacters: Set<String> = []
        var supportsCompletionResolve = false
    }

    private struct Document {
        var state: PCodeLSPDocumentState
        let key: PCodeLSPServerKey
    }

    private var slots: [PCodeLSPServerKey: Slot] = [:]
    private var documents: [String: Document] = [:]
    private var pendingChanges: [String: Task<Void, Never>] = [:]
    private var definitionProviders: [String: PCodeLSPDefinitionProvider] = [:]
    private var completionProviders: [String: PCodeLSPCompletionProvider] = [:]
    private var rootCache: [String: String] = [:]
    private let lifetime = PCodeLSPLifetime()
    private var lastBuffers: [PCodeOpenFileBuffer] = []
    /// Manager-wide, so a start in flight across `reloadRegistry()` never matches a new slot.
    private var nextGeneration = 0
    /// Incremented on each `reloadRegistry()` so an older reload task doesn't re-sync stale buffers.
    private var reloadGeneration = 0
    /// A server that stays up this long has its crash count forgiven.
    static let stableUptime: TimeInterval = 60

    /// Where `reloadRegistry()` reads the registry from: user settings by default, a fixed
    /// registry when one was injected.
    private let loadRegistry: () -> PCodeLSPRegistry

    /// Pass `registry` to pin it (tests); by default it comes from user settings and is
    /// re-read when `PCodeLSPConfigStore.didChangeNotification` posts.
    init(
        sessionDirectory: String,
        registry: PCodeLSPRegistry? = nil,
        environment: PCodeLSPEnvironment = .shared,
        folderTrust: PCodeFolderTrust = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.sessionDirectory = sessionDirectory
        let load: () -> PCodeLSPRegistry = registry.map { fixed in { fixed } } ?? { PCodeLSPManager.defaultRegistry() }
        loadRegistry = load
        self.registry = load()
        self.environment = environment
        self.folderTrust = folderTrust
        let lifetime = self.lifetime
        lifetime.addObserver(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            lifetime.terminateAll()
        }, in: .default)
        lifetime.addObserver(notificationCenter.addObserver(
            forName: PCodeLSPConfigStore.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadRegistry() }
        }, in: notificationCenter)
        lifetime.addObserver(notificationCenter.addObserver(
            forName: PCodeLSPConfigStore.recheckNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckMissingServers(force: true) }
        }, in: notificationCenter)
        lifetime.addObserver(folderTrust.notificationCenter.addObserver(
            forName: PCodeFolderTrust.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckTrustAndSync() }
        }, in: folderTrust.notificationCenter)
        lifetime.addObserver(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recheckTrustAndSync()
                self?.recheckMissingServers()
            }
        }, in: .default)
        armTrustWatcherIfNeeded()
    }

    deinit {
        lifetime.shutdownAll()
    }

    /// The configured registry; empty under unit tests so they never spawn servers.
    nonisolated static func defaultRegistry() -> PCodeLSPRegistry {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return PCodeLSPRegistry(servers: [])
        }
        return PCodeLSPConfigStore.loadRegistry()
    }

    func updateSessionDirectory(_ directory: String) {
        sessionDirectory = directory
        rootCache.removeAll()
    }

    // MARK: - Status

    /// The status of the server for `path`: nil when no server is configured for it or
    /// `path` is not an open editable document.
    func status(forPath path: String) -> PCodeLSPServerStatus? {
        guard let config = registry.server(forPath: path) else { return nil }
        if !config.isEnabled { return .unavailable(.disabled) }
        guard let doc = documents[path] else { return nil }
        return statusesByKey[doc.key]
    }

    private func setStatus(_ status: PCodeLSPServerStatus, for key: PCodeLSPServerKey) {
        if statusesByKey[key] == status && statuses[key.serverID] == status {
            return
        }
        if statusesByKey[key] != status {
            statusesByKey[key] = status
        }
        if statuses[key.serverID] != status {
            statuses[key.serverID] = status
        }
    }

    /// Re-reads overrides (after a settings change): stops every server and reopens the
    /// open documents under the new registry.
    func reloadRegistry(_ registry: PCodeLSPRegistry? = nil) {
        self.registry = registry ?? loadRegistry()
        reloadGeneration += 1
        let gen = reloadGeneration
        for (_, slot) in slots {
            if let client = slot.client {
                lifetime.remove(client)
                Task { await client.shutdown() }
            }
        }
        for task in pendingChanges.values { task.cancel() }
        pendingChanges.removeAll()
        slots.removeAll()
        documents.removeAll()
        definitionProviders.removeAll()
        completionProviders.removeAll()
        rootCache.removeAll()
        statuses.removeAll()
        statusesByKey.removeAll()
        PCodeLSPCompletionPopup.dismiss()
        let environment = self.environment
        Task { @MainActor [weak self] in
            await environment.invalidate()
            guard let self, self.reloadGeneration == gen else { return }
            // Includes buffers in a language that was just enabled.
            if !self.lastBuffers.isEmpty {
                self.syncOpenBuffers(self.lastBuffers)
            }
        }
    }

    /// Whether a server found missing at `since` should be looked for again.
    nonisolated static func isRecheckDue(notInstalledSince since: Date?, interval: TimeInterval, now: Date = Date()) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) >= interval
    }

    /// Looks again for servers found missing at least `recheckInterval` ago that open
    /// documents still want (the user may have just installed one). Pass `force: true`
    /// for an explicit user re-check that should not wait for `recheckInterval`.
    func recheckMissingServers(force: Bool = false) {
        let wanted = Set(documents.values.map(\.key))
        for (key, slot) in slots where slot.notInstalledSince != nil && wanted.contains(key) {
            if !force && PCodeLSPHintDismissals.shared.isDismissed(key.serverID) {
                continue
            }
            ensureClient(key, forceRecheck: force)
        }
    }

    /// Re-checks or retries the language server for `path` right away (from the editor
    /// hint strip), re-capturing its project environment and resetting crash backoff.
    func retryServer(forPath path: String) {
        guard let doc = documents[path] else { return }
        var slot = slots[doc.key] ?? Slot()
        guard slot.client == nil, !slot.isStarting else { return }
        slot.isDisabled = false
        slot.notInstalledSince = nil
        slot.crashCount = 0
        slot.nextRetry = Date.distantPast
        slots[doc.key] = slot
        ensureClient(doc.key, forceRecheck: true)
    }

    /// Marks `scopePath` as trusted via `folderTrust` and immediately re-evaluates any
    /// language servers paused for untrusted folders.
    @discardableResult
    func trustFolder(scopePath: String) -> PCodeFolderTrustStatus {
        let updated = folderTrust.setTrust(for: scopePath, trusted: true)
        recheckTrustAndSync()
        return updated
    }

    /// Re-evaluates folder trust for all open document server keys, starting any paused
    /// servers whose workspace is now trusted and stopping any running servers whose
    /// workspace became untrusted.
    func recheckTrustAndSync() {
        armTrustWatcherIfNeeded()
        let wantedKeys = Set(documents.values.map(\.key))
        guard !wantedKeys.isEmpty else { return }
        for key in wantedKeys {
            let trust = folderTrust.trustStatus(for: key.root)
            if trust.trusted {
                if case .pausedUntrusted = statusesByKey[key] {
                    var slot = slots[key] ?? Slot()
                    slot.isDisabled = false
                    slot.notInstalledSince = nil
                    slot.crashCount = 0
                    slot.nextRetry = Date.distantPast
                    slots[key] = slot
                    ensureClient(key)
                }
            } else {
                let paused = PCodeLSPServerStatus.pausedUntrusted(scopePath: trust.scope.path)
                if statusesByKey[key] != paused || slots[key]?.client != nil || slots[key]?.isStarting == true {
                    var slot = slots[key] ?? Slot()
                    nextGeneration += 1
                    slot.generation = nextGeneration
                    slot.isStarting = false
                    slot.isDisabled = false
                    if let client = slot.client {
                        lifetime.remove(client)
                        slot.client = nil
                        Task { await client.shutdown() }
                    }
                    slots[key] = slot
                    for (path, var doc) in documents where doc.key == key {
                        doc.state.markClosedOnServer()
                        documents[path] = doc
                    }
                    setStatus(paused, for: key)
                }
            }
        }
    }

    private func armTrustWatcherIfNeeded() {
        guard !lifetime.hasTrustWatcher else { return }
        let dir = folderTrust.configDirectoryURL.path
        let fd = Darwin.open(dir, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            let dirMoved = !flags.isDisjoint(with: [.delete, .rename])
            Task { @MainActor [weak self] in
                guard let self else { return }
                if dirMoved {
                    self.lifetime.setTrustWatcher(nil)
                    self.armTrustWatcherIfNeeded()
                }
                self.recheckTrustAndSync()
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        lifetime.setTrustWatcher(source)
        source.resume()
    }

    // MARK: - Document Sync

    /// Mirrors the store's open buffers: `didOpen` for new ones, (debounced) `didChange`
    /// when text changed (typing, save-as-you-go, reload from disk), `didClose` for
    /// closed ones. Called on every `openBuffers` change; cheap when nothing changed.
    func syncOpenBuffers(_ buffers: [PCodeOpenFileBuffer]) {
        lastBuffers = buffers
        var seen = Set<String>()
        for buffer in buffers where buffer.canEdit {
            if var doc = documents[buffer.path] {
                seen.insert(buffer.path)
                if doc.state.text != buffer.text {
                    doc.state.update(text: buffer.text)
                    documents[buffer.path] = doc
                    scheduleChange(path: buffer.path)
                }
            } else if addDocument(path: buffer.path, text: buffer.text) {
                seen.insert(buffer.path)
            }
        }
        for path in documents.keys where !seen.contains(path) {
            closeDocument(path: path)
        }
    }

    /// `didSave` after the store wrote `path` (after flushing any pending change).
    func didSave(path: String) {
        sendPendingChange(path: path)
        guard let doc = documents[path], doc.state.isOpenOnServer,
              let slot = slots[doc.key], let client = slot.client
        else { return }
        let text = slot.saveIncludesText ? doc.state.text : nil
        client.send(.textDocumentDidSave(DidSaveTextDocumentParams(uri: doc.state.uri, text: text)))
    }

    @discardableResult
    private func addDocument(path: String, text: String) -> Bool {
        guard let config = registry.server(forPath: path), config.isEnabled,
              let languageID = config.languageID(forPath: path)
        else { return false }
        let key = serverKey(forPath: path, config: config)
        documents[path] = Document(
            state: PCodeLSPDocumentState(uri: PCodeLSPURI.uri(forPath: path), languageID: languageID, text: text),
            key: key
        )
        if slots[key]?.client != nil {
            openOnServer(path: path)
        } else {
            ensureClient(key)
        }
        return true
    }

    private func closeDocument(path: String) {
        pendingChanges.removeValue(forKey: path)?.cancel()
        definitionProviders.removeValue(forKey: path)
        completionProviders.removeValue(forKey: path)
        guard let doc = documents.removeValue(forKey: path) else { return }
        if doc.state.isOpenOnServer, let client = slots[doc.key]?.client {
            client.send(.textDocumentDidClose(DidCloseTextDocumentParams(uri: doc.state.uri)))
        }
    }

    private func openOnServer(path: String) {
        guard var doc = documents[path], !doc.state.isOpenOnServer,
              let client = slots[doc.key]?.client
        else { return }
        let params = doc.state.makeOpen()
        documents[path] = doc
        client.send(.textDocumentDidOpen(params))
    }

    private func scheduleChange(path: String) {
        pendingChanges[path]?.cancel()
        let delay = UInt64(debounceInterval * 1_000_000_000)
        pendingChanges[path] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.sendPendingChange(path: path)
        }
    }

    private func sendPendingChange(path: String) {
        pendingChanges.removeValue(forKey: path)?.cancel()
        guard var doc = documents[path] else { return }
        guard let client = slots[doc.key]?.client else {
            // Skip while paused for an untrusted folder (trust updates go through recheckTrustAndSync).
            guard statusesByKey[doc.key]?.untrustedScopePath == nil else { return }
            // Restart a crashed server on use; it reopens documents when it is up.
            ensureClient(doc.key)
            return
        }
        guard let params = doc.state.makeChange() else { return }
        documents[path] = doc
        client.send(.textDocumentDidChange(params))
    }

    // MARK: - Requests

    /// Brings the server up to date with `path` and returns what a request needs, or
    /// nil when no server is running for it (one may be starting). `currentText` is the
    /// editor's text when it may be ahead of the store's buffer.
    func documentContext(forPath path: String, currentText: String? = nil) async -> PCodeLSPDocumentContext? {
        guard var doc = documents[path] else { return nil }
        if let currentText, currentText != doc.state.text {
            doc.state.update(text: currentText)
            documents[path] = doc
        }
        guard let client = slots[doc.key]?.client else {
            ensureClient(doc.key)
            return nil
        }
        openOnServer(path: path)
        sendPendingChange(path: path)
        guard let synced = documents[path] else { return nil }
        guard await client.flush() else { return nil }
        return PCodeLSPDocumentContext(client: client, uri: synced.state.uri, text: synced.state.text)
    }

    /// Definition links for the symbol at `utf16Offset` in `text` (the editor's text
    /// for `path`), or nil when there is no server or the request failed.
    func definitionLinks(path: String, utf16Offset: Int, text: String) async -> [JumpToDefinitionLink]? {
        guard let context = await documentContext(forPath: path, currentText: text) else { return nil }
        let position = PCodeLSPText.position(utf16Offset: utf16Offset, in: context.text)
        let response: DefinitionResponse
        do {
            response = try await context.client.definition(uri: context.uri, position: position)
        } catch {
            PCodeLSPLog.logger.notice("definition failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        let targets = PCodeLSPDefinitions.targets(from: response)
        let otherPaths = Set(targets.compactMap { PCodeLSPURI.path(forURI: $0.uri) })
            .filter { !PCodeLSPURI.samePath($0, path) }
        var texts: [String: String] = [:]
        var unread: [String] = []
        for other in otherPaths {
            if let open = documents[other]?.state.text {
                texts[other] = open
            } else {
                unread.append(other)
            }
        }
        let toRead = unread
        let fromDisk = await Task.detached(priority: .userInitiated) {
            var loaded: [String: String] = [:]
            for other in toRead {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: other)),
                   Int64(data.count) <= PCodeInspectorFilesStore.maxEditableFileBytes,
                   let text = String(data: data, encoding: .utf8) {
                    loaded[other] = text
                }
            }
            return loaded
        }.value
        texts.merge(fromDisk) { open, _ in open }
        return PCodeLSPDefinitions.links(
            for: targets, currentPath: path, currentText: context.text, textForPath: { texts[$0] }
        )
    }

    /// Opens a definition in another file through the store's open + jump-to-line path.
    func open(_ link: JumpToDefinitionLink) {
        guard let url = link.url else { return }
        openLocation?(url.path, max(1, link.targetRange.start.line))
    }

    /// The jump-to-definition delegate for `path`'s editor, or nil when its language has
    /// no usable server. Cached per path because the editor holds it weakly.
    func definitionProvider(forPath path: String) -> PCodeLSPDefinitionProvider? {
        guard let config = registry.server(forPath: path), config.isEnabled,
              status(forPath: path)?.isUsable ?? true
        else { return nil }
        if let existing = definitionProviders[path] { return existing }
        let provider = PCodeLSPDefinitionProvider(manager: self, path: path)
        definitionProviders[path] = provider
        return provider
    }

    // MARK: - Completion seam

    /// The autocompletion delegate for `path`'s editor, or nil when its language has no
    /// usable server. Cached per path because the editor holds it weakly.
    func completionProvider(forPath path: String) -> PCodeLSPCompletionProvider? {
        guard let config = registry.server(forPath: path), config.isEnabled,
              status(forPath: path)?.isUsable ?? true
        else { return nil }
        if let existing = completionProviders[path] { return existing }
        let provider = PCodeLSPCompletionProvider(manager: self, path: path)
        completionProviders[path] = provider
        return provider
    }

    /// Characters that should open completion as soon as they are typed (from the
    /// server's `completionProvider.triggerCharacters`); empty until it has started.
    func completionTriggerCharacters(forPath path: String) -> Set<String> {
        guard let doc = documents[path] else { return [] }
        return slots[doc.key]?.triggerCharacters ?? []
    }

    func supportsCompletionResolve(forPath path: String) -> Bool {
        guard let doc = documents[path] else { return false }
        return slots[doc.key]?.supportsCompletionResolve ?? false
    }

    /// `textDocument/completion` at `utf16Offset` in `text` (the editor's text for
    /// `path`); nil when there is no server or the request failed.
    func completion(
        path: String,
        utf16Offset: Int,
        text: String,
        triggerCharacter: String? = nil
    ) async -> CompletionResponse {
        guard let context = await documentContext(forPath: path, currentText: text) else { return nil }
        let position = PCodeLSPText.position(utf16Offset: utf16Offset, in: context.text)
        do {
            return try await context.client.completion(
                uri: context.uri, position: position, triggerCharacter: triggerCharacter
            )
        } catch {
            PCodeLSPLog.logger.debug("completion failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// `completionItem/resolve` for an item from `completion(path:...)`; nil on failure
    /// or when the server doesn't resolve.
    func resolveCompletion(_ item: CompletionItem, path: String) async -> CompletionItem? {
        guard let doc = documents[path], let slot = slots[doc.key], slot.supportsCompletionResolve,
              let client = slot.client
        else { return nil }
        return try? await client.resolveCompletion(item)
    }

    // MARK: - Server Lifecycle

    /// The server a file belongs to. A file outside the session directory (a library or
    /// SDK file reached by a jump) joins a server already up for its language rather
    /// than starting one rooted in the module cache or `node_modules`.
    private func serverKey(forPath path: String, config: PCodeLSPServerConfig) -> PCodeLSPServerKey {
        if !sessionDirectory.isEmpty, !PCodeLSPWorkspaceRoot.isInside(path, directory: sessionDirectory) {
            let live = slots.filter { $0.key.serverID == config.id && ($0.value.client != nil || $0.value.isStarting) }
                .map(\.key)
                .sorted { $0.root < $1.root }
            // Prefer the server whose root holds the session directory.
            let session = sessionDirectory + "/"
            if let existing = live.first(where: { PCodeLSPWorkspaceRoot.isInside(session, directory: $0.root) })
                ?? live.first {
                return existing
            }
        }
        return PCodeLSPServerKey(serverID: config.id, root: root(forPath: path, config: config))
    }

    private func root(forPath path: String, config: PCodeLSPServerConfig) -> String {
        let cacheKey = config.id + "\u{0}" + (path as NSString).deletingLastPathComponent
        if let cached = rootCache[cacheKey] { return cached }
        let root = PCodeLSPWorkspaceRoot.find(
            forFile: path, markers: config.rootMarkers, sessionDirectory: sessionDirectory
        )
        rootCache[cacheKey] = root
        return root
    }

    /// Starts the server for `key` unless it is untrusted, running, starting, disabled or
    /// backing off after a crash.
    private func ensureClient(_ key: PCodeLSPServerKey, forceRecheck: Bool = false) {
        let trust = folderTrust.trustStatus(for: key.root)
        guard trust.trusted else {
            var slot = slots[key] ?? Slot()
            slot.isStarting = false
            slots[key] = slot
            setStatus(.pausedUntrusted(scopePath: trust.scope.path), for: key)
            return
        }
        var slot = slots[key] ?? Slot()
        // A missing server may have been installed since; look again (with a fresh
        // environment, in case it came with a PATH change) once the verdict is stale.
        var recheck = forceRecheck
        if slot.isDisabled,
           forceRecheck || Self.isRecheckDue(notInstalledSince: slot.notInstalledSince, interval: recheckInterval)
        {
            slot.isDisabled = false
            slot.notInstalledSince = nil
            recheck = true
        }
        guard slot.client == nil, !slot.isStarting, !slot.isDisabled, Date() >= slot.nextRetry,
              let config = registry.server(id: key.serverID)
        else { return }
        slot.isStarting = true
        nextGeneration += 1
        slot.generation = nextGeneration
        let generation = slot.generation
        slots[key] = slot
        if forceRecheck || statusesByKey[key] == nil || statusesByKey[key]?.isUsable == true
            || statusesByKey[key]?.untrustedScopePath != nil
        {
            setStatus(.starting, for: key)
        }

        let environment = self.environment
        Task { [weak self] in
            if recheck { await environment.invalidate(directory: key.root) }
            let env = await environment.environment(for: key.root)
            let resolved = await Task.detached(priority: .userInitiated) {
                PCodeLSPLaunchResolver.resolve(config, environment: env, workingDirectory: key.root)
            }.value
            guard let self, self.slots[key]?.generation == generation else { return }
            switch resolved {
            case .failure(let reason):
                self.serverUnavailable(key, generation: generation, reason: reason)
            case .success(let launch):
                let client = PCodeLSPClient(key: key, launch: launch) { [weak self] status, expected in
                    Task { @MainActor in
                        self?.clientExited(key, generation: generation, status: status, expected: expected)
                    }
                }
                self.lifetime.add(client)
                do {
                    let response = try await client.start()
                    let triggers = await client.completionTriggerCharacters
                    let resolves = await client.supportsCompletionResolve
                    let includesText = await client.saveIncludesText
                    self.clientStarted(
                        key, generation: generation, client: client,
                        serverName: response.serverInfo?.name ?? (launch.executablePath as NSString).lastPathComponent,
                        triggers: triggers, resolves: resolves, includesText: includesText
                    )
                } catch {
                    self.lifetime.remove(client)
                    self.clientFailedToStart(key, generation: generation, error: error)
                }
            }
        }
    }

    private func serverUnavailable(_ key: PCodeLSPServerKey, generation: Int, reason: PCodeLSPUnavailable) {
        guard var slot = slots[key], slot.generation == generation else { return }
        slot.isStarting = false
        slot.isDisabled = true
        if case .notInstalled = reason { slot.notInstalledSince = Date() }
        slots[key] = slot
        setStatus(.unavailable(reason), for: key)
        PCodeLSPLog.logger.notice("\(key.serverID, privacy: .public): \(reason.message, privacy: .public)")
    }

    private func clientStarted(
        _ key: PCodeLSPServerKey,
        generation: Int,
        client: PCodeLSPClient,
        serverName: String,
        triggers: Set<String>,
        resolves: Bool,
        includesText: Bool
    ) {
        guard var slot = slots[key], slot.generation == generation else {
            // Superseded (registry reloaded) while starting.
            lifetime.remove(client)
            Task { await client.shutdown() }
            return
        }
        slot.isStarting = false
        slot.client = client
        slot.triggerCharacters = triggers
        slot.supportsCompletionResolve = resolves
        slot.saveIncludesText = includesText
        slot.startedAt = Date()
        slots[key] = slot
        setStatus(.running(serverName: serverName), for: key)
        for (path, doc) in documents where doc.key == key {
            openOnServer(path: path)
        }
    }

    private func clientFailedToStart(_ key: PCodeLSPServerKey, generation: Int, error: Error) {
        guard var slot = slots[key], slot.generation == generation else { return }
        slot.isStarting = false
        slots[key] = slot
        PCodeLSPLog.logger.error("\(key.serverID, privacy: .public) failed to start: \(String(describing: error), privacy: .public)")
        recordCrash(key, message: "Failed to start: \(error)")
    }

    private func clientExited(_ key: PCodeLSPServerKey, generation: Int, status: Int32, expected: Bool) {
        guard var slot = slots[key], slot.generation == generation else { return }
        // Died during `initialize`: the start-failure path counts it, once.
        if slot.isStarting { return }
        if Date().timeIntervalSince(slot.startedAt) >= Self.stableUptime {
            slot.crashCount = 0
        }
        if let client = slot.client { lifetime.remove(client) }
        slot.client = nil
        slots[key] = slot
        for (path, var doc) in documents where doc.key == key {
            doc.state.markClosedOnServer()
            documents[path] = doc
        }
        guard !expected else { return }
        recordCrash(key, message: "Exited with status \(status)")
    }

    /// Backs off 2, 4, ... seconds before the next start on use; gives up after
    /// `maxCrashes`.
    private func recordCrash(_ key: PCodeLSPServerKey, message: String) {
        guard var slot = slots[key] else { return }
        slot.crashCount += 1
        if slot.crashCount >= Self.maxCrashes {
            slot.isDisabled = true
            setStatus(.failed(message), for: key)
        } else {
            slot.nextRetry = Date().addingTimeInterval(pow(2, Double(slot.crashCount)))
            setStatus(.crashed(message), for: key)
        }
        slots[key] = slot
    }
}

/// Clients to stop when the manager goes away or the app quits; reachable from
/// `deinit` and notification callbacks, which aren't main-actor isolated.
final class PCodeLSPLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var clients: [ObjectIdentifier: PCodeLSPClient] = [:]
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var trustWatcher: DispatchSourceFileSystemObject?

    func add(_ client: PCodeLSPClient) {
        lock.lock()
        clients[ObjectIdentifier(client)] = client
        lock.unlock()
    }

    func remove(_ client: PCodeLSPClient) {
        lock.lock()
        clients.removeValue(forKey: ObjectIdentifier(client))
        lock.unlock()
    }

    func addObserver(_ observer: NSObjectProtocol, in center: NotificationCenter) {
        lock.lock()
        observers.append((center, observer))
        lock.unlock()
    }

    var hasTrustWatcher: Bool {
        lock.lock()
        defer { lock.unlock() }
        return trustWatcher != nil
    }

    func setTrustWatcher(_ source: DispatchSourceFileSystemObject?) {
        lock.lock()
        let previous = trustWatcher
        trustWatcher = source
        lock.unlock()
        previous?.cancel()
    }

    private func takeAll() -> ([PCodeLSPClient], [(NotificationCenter, NSObjectProtocol)], DispatchSourceFileSystemObject?) {
        lock.lock()
        defer { lock.unlock() }
        let taken = (Array(clients.values), observers, trustWatcher)
        clients.removeAll()
        observers.removeAll()
        trustWatcher = nil
        return taken
    }

    /// Workspace closed: a polite `shutdown`/`exit` in the background.
    func shutdownAll() {
        let (clients, observers, watcher) = takeAll()
        watcher?.cancel()
        for (center, observer) in observers {
            center.removeObserver(observer)
        }
        for client in clients {
            Task.detached { await client.shutdown() }
        }
    }

    /// App quitting: no time for a handshake.
    func terminateAll() {
        let (clients, _, watcher) = takeAll()
        watcher?.cancel()
        clients.forEach { $0.terminateNow() }
    }
}

/// `JumpToDefinitionDelegate` for one open file. The editor holds it weakly, so the
/// manager keeps it (`definitionProvider(forPath:)`).
final class PCodeLSPDefinitionProvider: JumpToDefinitionDelegate {
    private weak var manager: PCodeLSPManager?
    let path: String

    init(manager: PCodeLSPManager, path: String) {
        self.manager = manager
        self.path = path
    }

    func queryLinks(forRange range: NSRange, textView: TextViewController) async -> [JumpToDefinitionLink]? {
        let text = await MainActor.run { textView.text }
        guard let manager else { return nil }
        return await manager.definitionLinks(path: path, utf16Offset: range.location, text: text)
    }

    func openLink(link: JumpToDefinitionLink) {
        MainActor.assumeIsolated {
            manager?.open(link)
        }
    }
}
