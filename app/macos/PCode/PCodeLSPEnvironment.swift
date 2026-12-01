import Foundation

/// The user's login-shell environment for a directory.
///
/// A GUI app inherits launchd's minimal `PATH`, and tools such as `gopls` or
/// `pyright-langserver` are often installed per directory (mise, asdf), so a server is
/// launched with the environment an interactive login shell has in the project root.
/// Captured once per directory and cached. Prompt hooks don't run under `-c`, so
/// direnv's `.envrc` would not load (mise's activation runs its hook itself); when
/// `direnv` is on the captured `PATH`, its `export json` for the directory is merged in.
actor PCodeLSPEnvironment {
    static let shared = PCodeLSPEnvironment()

    static let marker = "__PCODE_LSP_ENV_BEGIN__"
    static let timeout: TimeInterval = 10

    /// High-value LLM/cloud API keys that no language server needs; stripped before
    /// launching LSP child processes so untrusted or buggy servers cannot read them.
    nonisolated static let scrubbedExactKeys: Set<String> = [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "OPENROUTER_API_KEY",
        "GROK_API_KEY",
        "XAI_API_KEY",
    ]

    /// Internal pcode variable prefixes stripped from LSP child environments.
    nonisolated static let scrubbedPrefixes: [String] = [
        "PCODE_",
    ]

    /// Removes LLM/cloud credentials and internal `PCODE_*` tokens while preserving
    /// per-project toolchain variables (`PATH`, `GOPATH`, `CARGO_HOME`, `VIRTUAL_ENV`,
    /// `mise`, `asdf`, etc.).
    nonisolated static func scrubbingSecrets(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            if scrubbedExactKeys.contains(key) { return false }
            if scrubbedPrefixes.contains(where: { key.hasPrefix($0) }) { return false }
            return true
        }
    }

    private var cache: [String: [String: String]] = [:]
    private var inFlight: [String: (generation: Int, task: Task<[String: String]?, Never>)] = [:]
    private var generation = 0
    private let captureEnvironment: @Sendable (String) -> [String: String]?

    /// `capture` reads the environment for a directory (tests pass a fixed one).
    init(capture: @escaping @Sendable (String) -> [String: String]? = { PCodeLSPEnvironment.capture(in: $0) }) {
        captureEnvironment = capture
    }

    /// The login-shell environment in `directory` (with LLM/cloud keys and `PCODE_*`
    /// tokens stripped), or the scrubbed app environment if the shell fails or times out.
    /// A fallback is never cached so transient capture failures do not poison subsequent
    /// lookups.
    func environment(for directory: String) async -> [String: String] {
        if let cached = cache[directory] { return cached }
        if let existing = inFlight[directory] {
            let value = await existing.task.value ?? ProcessInfo.processInfo.environment
            return Self.scrubbingSecrets(value)
        }
        let gen = generation
        let capture = captureEnvironment
        let task = Task.detached(priority: .utility) {
            capture(directory).map { Self.scrubbingSecrets($0) }
        }
        inFlight[directory] = (gen, task)
        let captured = await task.value
        if inFlight[directory]?.generation == gen {
            inFlight[directory] = nil
            if let captured {
                cache[directory] = captured
            }
        }
        return captured ?? Self.scrubbingSecrets(ProcessInfo.processInfo.environment)
    }

    func invalidate() {
        generation += 1
        cache.removeAll()
        inFlight.removeAll()
    }

    func invalidate(directory: String) {
        generation += 1
        cache[directory] = nil
        inFlight[directory] = nil
    }

    /// Runs `$SHELL -l -i -c 'echo marker; env -0'` in `directory`, then without `-i`
    /// if that fails. Blocking; call off the main thread.
    nonisolated static func capture(in directory: String) -> [String: String]? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let script = "echo \(marker); /usr/bin/env -0"
        for flags in [["-l", "-i"], ["-l"]] {
            if let output = run(shell, arguments: flags + ["-c", script], directory: directory),
               let env = parse(output), env["PATH"] != nil {
                return scrubbingSecrets(withDirenv(env, in: directory))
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

    /// `env` with the directory's `.envrc` applied by `direnv export json`, when direnv
    /// is on its `PATH`. Fails soft: an unallowed or broken `.envrc` leaves `env` as is.
    nonisolated static func withDirenv(_ env: [String: String], in directory: String) -> [String: String] {
        guard FileManager.default.fileExists(atPath: directory),
              let direnv = PCodeExternalEditor.resolveExecutable("direnv", environment: env),
              let output = run(direnv, arguments: ["export", "json"], directory: directory, environment: env)
        else { return env }
        return mergingDirenvExport(output, into: env)
    }

    /// Applies `direnv export json` output: a JSON object of variables to set, with
    /// `null` for ones to unset. Empty or unreadable output changes nothing.
    nonisolated static func mergingDirenvExport(_ output: Data, into env: [String: String]) -> [String: String] {
        guard !output.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
        else { return env }
        var merged = env
        for (key, value) in object {
            if let value = value as? String {
                merged[key] = value
            } else if value is NSNull {
                merged[key] = nil
            }
        }
        return merged
    }

    private nonisolated static func run(
        _ shell: String, arguments: [String], directory: String, environment: [String: String]? = nil
    ) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        if let environment { process.environment = environment }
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
            PCodeLSPLog.logger.error("\((shell as NSString).lastPathComponent, privacy: .public) timed out reading the environment")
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
