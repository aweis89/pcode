import Darwin
import Foundation
import JSONRPC
import LanguageServerProtocol

/// One running server: a server config launched in a project root.
struct PCodeLSPServerKey: Hashable, Sendable {
    let serverID: String
    let root: String
}

enum PCodeLSPClientError: Error, Equatable {
    case notRunning
    case timedOut
    case unsupported
}

/// One language-server process and its JSON-RPC connection.
///
/// Launches the server itself (stdin/stdout pipes, Content-Length framing by
/// `JSONRPCServerConnection`), runs `initialize`/`initialized`, owns the only consumer
/// of the connection's event sequence (answering every server request), and sends
/// notifications in order through one queue. It does not restart itself: when the
/// process exits, `onExit` fires and `PCodeLSPManager` decides what to do.
actor PCodeLSPClient {
    nonisolated let key: PCodeLSPServerKey
    nonisolated let launch: PCodeLSPLaunch

    /// The server's capabilities from `initialize`, once started.
    private(set) var capabilities: ServerCapabilities?
    private(set) var serverName: String?

    private nonisolated let process = PCodeLSPProcessBox()
    private nonisolated let onExit: @Sendable (_ status: Int32, _ expected: Bool) -> Void
    private var connection: JSONRPCServerConnection?
    private var isRunning = false

    private enum Outgoing: Sendable {
        case notification(ClientNotification)
        case barrier(CheckedContinuation<Void, Never>)
    }

    private nonisolated let outgoing: AsyncStream<Outgoing>
    private nonisolated let outgoingContinuation: AsyncStream<Outgoing>.Continuation
    private var pumpStarted = false

    init(
        key: PCodeLSPServerKey,
        launch: PCodeLSPLaunch,
        onExit: @escaping @Sendable (_ status: Int32, _ expected: Bool) -> Void
    ) {
        self.key = key
        self.launch = launch
        self.onExit = onExit
        var continuation: AsyncStream<Outgoing>.Continuation!
        outgoing = AsyncStream { continuation = $0 }
        outgoingContinuation = continuation
    }

    // MARK: - Lifecycle

    /// Launches the process and runs the `initialize` handshake.
    func start() async throws -> InitializationResponse {
        defer { startOutgoingPump() }
        let connection = try launchProcess()
        self.connection = connection

        let pumpKey = key
        Task.detached(priority: .utility) {
            // The single consumer of the event sequence.
            let events = await connection.eventSequence
            for await event in events {
                await Self.handle(event, key: pumpKey)
            }
        }

        do {
            let response: InitializationResponse = try await PCodeLSPTimeout.run(seconds: 60) {
                try await connection.initialize(Self.initializeParams(root: pumpKey.root))
            }
            try await connection.initialized(InitializedParams())
            capabilities = response.capabilities
            serverName = response.serverInfo?.name
            isRunning = true
            return response
        } catch {
            process.markExpectedExit()
            process.terminate()
            outgoingContinuation.finish()
            throw error
        }
    }

    /// `shutdown` then `exit`, then kills the process if it is still running.
    func shutdown() async {
        process.markExpectedExit()
        let wasRunning = isRunning
        isRunning = false
        if wasRunning, let connection {
            // Bounded: a server that stopped reading stdin blocks writes.
            _ = try? await PCodeLSPTimeout.run(seconds: 2) { try await connection.shutdown() }
            _ = try? await PCodeLSPTimeout.run(seconds: 1) { try await connection.exit() }
        }
        outgoingContinuation.finish()
        for _ in 0..<20 where process.isRunning {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        process.terminate()
    }

    /// Kills the process now (app quit); no handshake.
    nonisolated func terminateNow() {
        process.markExpectedExit()
        process.terminate()
        outgoingContinuation.finish()
    }

    // MARK: - Notifications (ordered)

    /// Queues a notification; notifications are written in the order they are queued.
    nonisolated func send(_ notification: ClientNotification) {
        outgoingContinuation.yield(.notification(notification))
    }

    /// Returns once every notification queued before it has been written, so a request
    /// sent next sees the same document text the editor has. False if that took longer
    /// than `timeout` (a server that stopped reading stdin): don't send the request.
    @discardableResult
    nonisolated func flush(timeout: TimeInterval = 5) async -> Bool {
        let outgoing = outgoingContinuation
        do {
            try await PCodeLSPTimeout.run(seconds: timeout) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if case .terminated = outgoing.yield(.barrier(continuation)) {
                        continuation.resume()
                    }
                }
            }
            return true
        } catch {
            PCodeLSPLog.logger.notice("\(self.key.serverID, privacy: .public) is not reading its input")
            return false
        }
    }

    private func startOutgoingPump() {
        guard !pumpStarted else { return }
        pumpStarted = true
        let stream = outgoing
        Task.detached(priority: .userInitiated) { [weak self] in
            for await item in stream {
                switch item {
                case .barrier(let continuation):
                    continuation.resume()
                case .notification(let notification):
                    guard let connection = await self?.connection else { continue }
                    do {
                        try await connection.sendNotification(notification)
                    } catch {
                        PCodeLSPLog.logger.debug("lsp notification failed: \(String(describing: error), privacy: .public)")
                    }
                }
            }
        }
    }

    // MARK: - Requests

    /// Sends a request once the server is initialized. Times out rather than waiting
    /// forever on a wedged server.
    func request<Response: Decodable & Sendable>(
        _ request: ClientRequest,
        timeout: TimeInterval = 10
    ) async throws -> Response {
        guard isRunning, let connection else { throw PCodeLSPClientError.notRunning }
        return try await PCodeLSPTimeout.run(seconds: timeout) {
            try await connection.sendRequest(request)
        }
    }

    func definition(uri: DocumentUri, position: Position) async throws -> DefinitionResponse {
        try await request(.definition(TextDocumentPositionParams(uri: uri, position: position), ClientRequest.NullHandler))
    }

    /// `textDocument/completion`. Pass `triggerCharacter` when a typed trigger
    /// character (see `completionTriggerCharacters`) opened the request.
    func completion(uri: DocumentUri, position: Position, triggerCharacter: String? = nil) async throws -> CompletionResponse {
        let context = CompletionContext(
            triggerKind: triggerCharacter == nil ? .invoked : .triggerCharacter,
            triggerCharacter: triggerCharacter
        )
        let params = CompletionParams(textDocument: TextDocumentIdentifier(uri: uri), position: position, context: context)
        return try await request(.completion(params, ClientRequest.NullHandler), timeout: 5)
    }

    /// `completionItem/resolve`, when `supportsCompletionResolve`.
    func resolveCompletion(_ item: CompletionItem) async throws -> CompletionItem {
        try await request(.completionItemResolve(item, ClientRequest.NullHandler), timeout: 5)
    }

    func hover(uri: DocumentUri, position: Position) async throws -> HoverResponse {
        try await request(.hover(TextDocumentPositionParams(uri: uri, position: position), ClientRequest.NullHandler))
    }

    var completionTriggerCharacters: Set<String> {
        Set(capabilities?.completionProvider?.triggerCharacters ?? [])
    }

    var supportsCompletion: Bool {
        capabilities?.completionProvider != nil
    }

    var supportsCompletionResolve: Bool {
        capabilities?.completionProvider?.resolveProvider ?? false
    }

    /// Whether `didSave` should carry the text (`save.includeText`).
    var saveIncludesText: Bool {
        capabilities?.textDocumentSync?.effectiveOptions.effectiveSave?.includeText ?? false
    }

    // MARK: - Process

    private func launchProcess() throws -> JSONRPCServerConnection {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launch.executablePath)
        proc.arguments = launch.arguments
        proc.environment = launch.environment
        proc.currentDirectoryURL = URL(fileURLWithPath: launch.workingDirectory, isDirectory: true)

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr
        // A write after the server dies must fail with EPIPE, not kill the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        var dataContinuation: AsyncStream<Data>.Continuation!
        let dataSequence = AsyncStream<Data> { dataContinuation = $0 }
        let dataSink = dataContinuation!
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                dataSink.finish()
            } else {
                dataSink.yield(chunk)
            }
        }

        let serverID = key.serverID
        let stderrLines = PCodeLSPLineBuffer()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in stderrLines.append(chunk) {
                PCodeLSPLog.logger.debug("[\(serverID, privacy: .public) stderr] \(line, privacy: .public)")
            }
        }

        let box = process
        let onExit = self.onExit
        let outgoing = outgoingContinuation
        let stdinHandle = stdin.fileHandleForWriting
        proc.terminationHandler = { finished in
            dataSink.finish()
            // End our pump (resolving pending flushes) and release the stdin descriptor.
            outgoing.finish()
            try? stdinHandle.close()
            let expected = box.expectedExit
            let status = finished.terminationStatus
            if !expected {
                PCodeLSPLog.logger.error("\(serverID, privacy: .public) language server exited with status \(status)")
            }
            onExit(status, expected)
        }

        try proc.run()
        process.set(proc)
        PCodeLSPLog.logger.info(
            "started \(self.launch.executablePath, privacy: .public) for \(serverID, privacy: .public) in \(self.launch.workingDirectory, privacy: .public)"
        )

        let writer = PCodeLSPPipeWriter(handle: stdin.fileHandleForWriting)
        let channel = DataChannel(writeHandler: { data in try await writer.write(data) }, dataSequence: dataSequence)
        return JSONRPCServerConnection(dataChannel: channel)
    }

    // MARK: - Server → client

    private static func handle(_ event: ServerEvent, key: PCodeLSPServerKey) async {
        let log = PCodeLSPLog.logger
        let id = key.serverID
        switch event {
        case .notification(let notification):
            switch notification {
            case .windowLogMessage(let params):
                switch params.type {
                case .error: log.error("[\(id, privacy: .public)] \(params.message, privacy: .public)")
                case .warning: log.notice("[\(id, privacy: .public)] \(params.message, privacy: .public)")
                default: log.debug("[\(id, privacy: .public)] \(params.message, privacy: .public)")
                }
            case .windowShowMessage(let params):
                log.notice("[\(id, privacy: .public) message] \(params.message, privacy: .public)")
            default:
                break
            }
        case .request(_, let request):
            switch request {
            case .workspaceConfiguration(let params, let handler):
                // No settings of our own: one null per requested item.
                await handler(.success(params.items.map { _ in LSPAny.null }))
            case .workspaceFolders(let handler):
                await handler(.success([workspaceFolder(root: key.root)]))
            case .clientRegisterCapability(_, let handler),
                 .clientUnregisterCapability(_, let handler),
                 .windowWorkDoneProgressCreate(_, let handler):
                await handler(nil)
            case .workspaceCodeLensRefresh(let handler),
                 .workspaceSemanticTokenRefresh(let handler):
                await handler(nil)
            case .windowShowMessageRequest(let params, let handler):
                log.notice("[\(id, privacy: .public) message] \(params.message, privacy: .public)")
                await handler(.success(nil))
            default:
                await request.relyWithError(PCodeLSPClientError.unsupported)
            }
        case .error(let error):
            log.error("[\(id, privacy: .public)] connection error: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Initialize

    static func workspaceFolder(root: String) -> WorkspaceFolder {
        WorkspaceFolder(uri: PCodeLSPURI.uri(forPath: root), name: (root as NSString).lastPathComponent)
    }

    static func initializeParams(root: String) -> InitializeParams {
        InitializeParams(
            processId: Int(ProcessInfo.processInfo.processIdentifier),
            clientInfo: InitializeParams.ClientInfo(name: "Pcode"),
            locale: nil,
            rootPath: root,
            rootUri: PCodeLSPURI.uri(forPath: root),
            initializationOptions: nil,
            capabilities: clientCapabilities,
            trace: nil,
            workspaceFolders: [workspaceFolder(root: root)]
        )
    }

    static let clientCapabilities: ClientCapabilities = {
        let completionItem = CompletionClientCapabilities.CompletionItem(
            snippetSupport: false,
            commitCharactersSupport: false,
            documentationFormat: [.markdown, .plaintext],
            deprecatedSupport: true,
            preselectSupport: false,
            insertReplaceSupport: false,
            resolveSupport: .init(properties: ["documentation", "detail"]),
            labelDetailsSupport: true
        )
        let textDocument = TextDocumentClientCapabilities(
            synchronization: TextDocumentSyncClientCapabilities(
                dynamicRegistration: false, willSave: false, willSaveWaitUntil: false, didSave: true
            ),
            completion: CompletionClientCapabilities(
                dynamicRegistration: false,
                completionItem: completionItem,
                contextSupport: true
            ),
            hover: HoverClientCapabilities(dynamicRegistration: false, contentFormat: [.markdown, .plaintext]),
            definition: DefinitionClientCapabilities(dynamicRegistration: false, linkSupport: true),
            publishDiagnostics: PublishDiagnosticsClientCapabilities(relatedInformation: false)
        )
        let workspace = ClientCapabilities.Workspace(
            applyEdit: false,
            workspaceEdit: nil,
            didChangeConfiguration: nil,
            didChangeWatchedFiles: nil,
            symbol: nil,
            executeCommand: nil,
            workspaceFolders: true,
            configuration: true,
            semanticTokens: nil
        )
        return ClientCapabilities(
            workspace: workspace,
            textDocument: textDocument,
            window: WindowClientCapabilities(workDoneProgress: false, showMessage: nil, showDocument: nil),
            general: nil,
            experimental: nil
        )
    }()
}

/// The server `Process`, shared with its termination handler and `terminateNow()`.
final class PCodeLSPProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var expected = false

    func set(_ process: Process) {
        lock.lock()
        self.process = process
        lock.unlock()
    }

    func markExpectedExit() {
        lock.lock()
        expected = true
        lock.unlock()
    }

    var expectedExit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expected
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    func terminate() {
        lock.lock()
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

/// Writes to the server's stdin off the cooperative pool (a full pipe blocks).
final class PCodeLSPPipeWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "pcode.lsp.stdin")

    init(handle: FileHandle) {
        self.handle = handle
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.handle.write(contentsOf: data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Splits a byte stream into lines for logging.
final class PCodeLSPLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    func append(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let lineData = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                lines.append(line)
            }
        }
        return lines
    }
}

/// Races an async operation against a deadline. The operation is cancelled on timeout,
/// but the caller is released either way (a hung server reply never blocks the UI).
enum PCodeLSPTimeout {
    static func run<T>(seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let once = PCodeLSPResumeOnce<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                once.set(continuation)
                let timer = Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    once.resume(.failure(PCodeLSPClientError.timedOut))
                }
                once.setWork(Task {
                    do {
                        let value = try await operation()
                        once.resume(.success(value))
                    } catch {
                        once.resume(.failure(error))
                    }
                    timer.cancel()
                })
            }
        } onCancel: {
            once.resume(.failure(CancellationError()))
        }
    }
}

final class PCodeLSPResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?
    private var work: Task<Void, Never>?
    private var done = false

    func set(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let early {
            lock.unlock()
            continuation.resume(with: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func setWork(_ task: Task<Void, Never>) {
        lock.lock()
        let finished = done
        work = task
        lock.unlock()
        if finished { task.cancel() }
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { early = result }
        let work = self.work
        lock.unlock()
        continuation?.resume(with: result)
        work?.cancel()
    }
}
