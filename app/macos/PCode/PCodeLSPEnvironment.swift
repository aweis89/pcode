import Foundation

/// The user's login-shell environment for a directory.
///
/// A GUI app inherits launchd's minimal `PATH`, and tools such as `gopls` or
/// `pyright-langserver` are often installed per directory (mise, asdf), so a server is
/// launched with the environment an interactive login shell has in the project root.
/// Captured once per directory and cached. Prompt hooks don't run under `-c`, so
/// direnv's `.envrc` is not loaded (mise's activation runs its hook itself).
actor PCodeLSPEnvironment {
    static let shared = PCodeLSPEnvironment()

    static let marker = "__PCODE_LSP_ENV_BEGIN__"
    static let timeout: TimeInterval = 10

    private var cache: [String: [String: String]] = [:]
    private var inFlight: [String: Task<[String: String], Never>] = [:]
    private let captureEnvironment: @Sendable (String) -> [String: String]?

    /// `capture` reads the environment for a directory (tests pass a fixed one).
    init(capture: @escaping @Sendable (String) -> [String: String]? = { PCodeLSPEnvironment.capture(in: $0) }) {
        captureEnvironment = capture
    }

    /// The login-shell environment in `directory`, or the app's own environment if the
    /// shell fails or times out.
    func environment(for directory: String) async -> [String: String] {
        if let cached = cache[directory] { return cached }
        if let task = inFlight[directory] { return await task.value }
        let capture = captureEnvironment
        let task = Task.detached(priority: .utility) {
            capture(directory) ?? ProcessInfo.processInfo.environment
        }
        inFlight[directory] = task
        let env = await task.value
        inFlight[directory] = nil
        cache[directory] = env
        return env
    }

    func invalidate() {
        cache.removeAll()
    }

    /// Runs `$SHELL -l -i -c 'echo marker; env -0'` in `directory`, then without `-i`
    /// if that fails. Blocking; call off the main thread.
    nonisolated static func capture(in directory: String) -> [String: String]? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let script = "echo \(marker); /usr/bin/env -0"
        for flags in [["-l", "-i"], ["-l"]] {
            if let output = run(shell, arguments: flags + ["-c", script], directory: directory),
               let env = parse(output), env["PATH"] != nil {
                return env
            }
        }
        PCodeLSPLog.logger.error("could not read the login shell environment in \(directory, privacy: .public)")
        return nil
    }

    /// Parses the shell's output: anything an rc file printed, the marker line, then
    /// `env -0`'s NUL-separated `KEY=value` entries.
    nonisolated static func parse(_ output: Data) -> [String: String]? {
        let markerLine = Data((marker + "\n").utf8)
        guard let range = output.range(of: markerLine) else { return nil }
        var entries = output[range.upperBound...].split(separator: 0, omittingEmptySubsequences: false)
        // `env -0` ends every entry with NUL; anything after the last one was cut off.
        entries.removeLast()
        var env: [String: String] = [:]
        for entry in entries where !entry.isEmpty {
            guard let text = String(data: Data(entry), encoding: .utf8),
                  let eq = text.firstIndex(of: "="), eq != text.startIndex
            else { continue }
            env[String(text[..<eq])] = String(text[text.index(after: eq)...])
        }
        return env.isEmpty ? nil : env
    }

    private nonisolated static func run(_ shell: String, arguments: [String], directory: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        if FileManager.default.fileExists(atPath: directory) {
            process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let collected = PCodeLSPDataBox()
        let done = DispatchSemaphore(value: 0)
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                done.signal()
            } else {
                collected.append(chunk)
            }
        }
        do {
            try process.run()
        } catch {
            out.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            out.fileHandleForReading.readabilityHandler = nil
            process.terminate()
            // An rc file's background job can hold stdout open past `env`; keep what
            // arrived if it parses.
            PCodeLSPLog.logger.error("login shell timed out reading the environment")
            return collected.data
        }
        process.waitUntilExit()
        return collected.data
    }
}

/// A lock-guarded `Data` accumulator for pipe callbacks.
final class PCodeLSPDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ chunk: Data) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
