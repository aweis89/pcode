import AppKit
import Foundation

/// Password managers the side-pane browser can fill from. Each is driven through its CLI so the
/// app never needs an extension API: `op` unlocks through the 1Password desktop app (Touch ID),
/// `bw` through a session key the app keeps in memory.
enum PCodeCredentialProviderKind: String, CaseIterable, Sendable {
    case onePassword = "op"
    case bitwarden = "bw"

    var displayName: String {
        switch self {
        case .onePassword: return "1Password"
        case .bitwarden: return "Bitwarden"
        }
    }
}

/// A login that matched the page, without its secrets. Safe to show in the picker.
struct PCodeCredentialItem: Identifiable, Hashable, Sendable {
    let provider: PCodeCredentialProviderKind
    let itemID: String
    let title: String
    let username: String
    let urls: [String]

    var id: String { provider.rawValue + ":" + itemID }
}

/// Secrets for one login. Lives only in Swift memory on the way into the page; never crosses the host RPC.
struct PCodeCredentialSecret: Sendable {
    var username: String
    var password: String
    var totp: String
}

enum PCodeCredentialError: LocalizedError, Equatable {
    case notInstalled(PCodeCredentialProviderKind)
    case bitwardenLocked
    case bitwardenLoggedOut
    case commandFailed(PCodeCredentialProviderKind, String)
    case timedOut(PCodeCredentialProviderKind)
    case invalidOutput(PCodeCredentialProviderKind)
    case itemDoesNotMatchPage

    var errorDescription: String? {
        switch self {
        case .notInstalled(let kind):
            return "\(kind.displayName) CLI (`\(kind.rawValue)`) is not installed."
        case .bitwardenLocked:
            return "Bitwarden vault is locked."
        case .bitwardenLoggedOut:
            return "Bitwarden CLI is not logged in. Run `bw login` in a terminal first."
        case .commandFailed(let kind, let detail):
            return "\(kind.displayName): \(detail)"
        case .timedOut(let kind):
            return "\(kind.displayName) did not respond in time."
        case .invalidOutput(let kind):
            return "\(kind.displayName) returned output pcode could not read."
        case .itemDoesNotMatchPage:
            return "That login is not saved for this site."
        }
    }
}

/// Decides whether a URL saved on a vault item may be filled into a page.
///
/// The page host must equal the item host or be a subdomain of it (a leading `www.` on the item is
/// ignored). An `https` item never fills an `http` page, a port saved on the item must match, and
/// a bare item host such as `com` never matches anything.
enum PCodeCredentialMatcher {
    static func matches(itemURL raw: String, pageURL: URL) -> Bool {
        guard let pageScheme = pageURL.scheme?.lowercased(),
              pageScheme == "http" || pageScheme == "https",
              let pageHost = pageURL.host?.lowercased(),
              !pageHost.isEmpty
        else { return false }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let hasScheme = trimmed.contains("://")
        guard let itemURL = URL(string: hasScheme ? trimmed : "https://" + trimmed),
              var itemHost = itemURL.host?.lowercased(),
              !itemHost.isEmpty
        else { return false }

        // A saved URL without a scheme counts as https: only an explicit `http://` item may
        // fill a plain-http page.
        let itemScheme = itemURL.scheme?.lowercased() ?? ""
        guard itemScheme == "http" || itemScheme == "https" else { return false }
        if itemScheme == "https" && pageScheme != "https" { return false }
        if let itemPort = itemURL.port, itemPort != effectivePort(pageURL) {
            return false
        }
        if itemHost.hasPrefix("www.") {
            itemHost.removeFirst(4)
        }
        guard itemHost.contains(".") || itemHost == "localhost" else { return false }
        return pageHost == itemHost || pageHost.hasSuffix("." + itemHost)
    }

    static func matchesAny(_ urls: [String], pageURL: URL) -> Bool {
        urls.contains { matches(itemURL: $0, pageURL: pageURL) }
    }

    /// The stricter rule for embedded frames: everything `matches` checks, and the saved URL
    /// names exactly the page's host (a leading `www.` on either side is ignored). A login
    /// saved for `example.com` does not exact-match a frame on `auth.example.com`.
    static func matchesExactHost(itemURL raw: String, pageURL: URL) -> Bool {
        guard matches(itemURL: raw, pageURL: pageURL),
              let pageHost = pageURL.host,
              let itemHost = savedHost(raw)
        else { return false }
        return strippingWWW(itemHost) == strippingWWW(pageHost)
    }

    static func matchesAnyExactHost(_ urls: [String], pageURL: URL) -> Bool {
        urls.contains { matchesExactHost(itemURL: $0, pageURL: pageURL) }
    }

    /// Whether an embedded frame on `frameHost` belongs to the same site as the top page on
    /// `topHost`. There is no public-suffix list here, so this compares hosts (ignoring a
    /// leading `www.`): `auth.example.com` inside `example.com` counts as another site, which
    /// only costs a confirmation, never a silent fill.
    static func isSameSite(_ frameHost: String, _ topHost: String) -> Bool {
        let frame = strippingWWW(frameHost)
        return !frame.isEmpty && frame == strippingWWW(topHost)
    }

    /// `isSameSite` on hosts, plus the same scheme and port: `https://example.com:8443` framed
    /// in `https://example.com` is another origin, so it needs the user's confirmation too.
    static func isSameSite(frame: URL, top: URL) -> Bool {
        guard let frameHost = frame.host, let topHost = top.host,
              frame.scheme?.lowercased() == top.scheme?.lowercased(),
              effectivePort(frame) == effectivePort(top)
        else { return false }
        return isSameSite(frameHost, topHost)
    }

    /// Lowercased host of a URL saved on a vault item (scheme optional).
    static func savedHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              let host = url.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        return host
    }

    static func strippingWWW(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }

    private static func effectivePort(_ url: URL) -> Int {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }
}

/// Parses CLI JSON. Kept separate from process handling so it can be unit-tested with fixtures.
enum PCodeCredentialParser {
    /// `op item list --categories Login --format json`
    static func onePasswordList(_ data: Data, pageURL: URL) throws -> [PCodeCredentialItem] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PCodeCredentialError.invalidOutput(.onePassword)
        }
        return rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let urls = ((row["urls"] as? [[String: Any]]) ?? []).compactMap { $0["href"] as? String }
            guard PCodeCredentialMatcher.matchesAny(urls, pageURL: pageURL) else { return nil }
            return PCodeCredentialItem(
                provider: .onePassword,
                itemID: id,
                title: (row["title"] as? String) ?? "(untitled)",
                username: (row["additional_information"] as? String) ?? "",
                urls: urls
            )
        }
    }

    /// `op item get <id> --format json`. Returns the item's URLs alongside its secrets so the
    /// caller can re-check the match against the live page.
    static func onePasswordItem(_ data: Data) throws -> (secret: PCodeCredentialSecret, urls: [String]) {
        guard let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PCodeCredentialError.invalidOutput(.onePassword)
        }
        var secret = PCodeCredentialSecret(username: "", password: "", totp: "")
        for field in (item["fields"] as? [[String: Any]]) ?? [] {
            let purpose = (field["purpose"] as? String) ?? ""
            let type = (field["type"] as? String) ?? ""
            if purpose == "USERNAME", secret.username.isEmpty {
                secret.username = (field["value"] as? String) ?? ""
            } else if purpose == "PASSWORD", secret.password.isEmpty {
                secret.password = (field["value"] as? String) ?? ""
            } else if type == "OTP", secret.totp.isEmpty {
                secret.totp = (field["totp"] as? String) ?? ""
            }
        }
        let urls = ((item["urls"] as? [[String: Any]]) ?? []).compactMap { $0["href"] as? String }
        return (secret, urls)
    }

    /// `bw list items --url <page>`. Reads only names, usernames, and URIs; passwords in the
    /// listing are ignored and fetched again per item once the user picks one.
    static func bitwardenList(_ data: Data, pageURL: URL) throws -> [PCodeCredentialItem] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PCodeCredentialError.invalidOutput(.bitwarden)
        }
        return rows.compactMap { row in
            guard let id = row["id"] as? String,
                  let login = row["login"] as? [String: Any]
            else { return nil }
            let urls = bitwardenURIs(login)
            guard PCodeCredentialMatcher.matchesAny(urls, pageURL: pageURL) else { return nil }
            return PCodeCredentialItem(
                provider: .bitwarden,
                itemID: id,
                title: (row["name"] as? String) ?? "(untitled)",
                username: (login["username"] as? String) ?? "",
                urls: urls
            )
        }
    }

    /// `bw get item <id>`. `hasTOTP` says whether `bw get totp` is worth calling.
    static func bitwardenItem(_ data: Data) throws -> (secret: PCodeCredentialSecret, urls: [String], hasTOTP: Bool) {
        guard let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let login = item["login"] as? [String: Any]
        else {
            throw PCodeCredentialError.invalidOutput(.bitwarden)
        }
        let secret = PCodeCredentialSecret(
            username: (login["username"] as? String) ?? "",
            password: (login["password"] as? String) ?? "",
            totp: ""
        )
        let hasTOTP = !((login["totp"] as? String) ?? "").isEmpty
        return (secret, bitwardenURIs(login), hasTOTP)
    }

    /// `bw status` -> `locked`, `unlocked`, or `unauthenticated`.
    static func bitwardenStatus(_ data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["status"] as? String
    }

    private static func bitwardenURIs(_ login: [String: Any]) -> [String] {
        ((login["uris"] as? [[String: Any]]) ?? []).compactMap { $0["uri"] as? String }
    }
}

/// Runs the password-manager CLIs. An actor so the in-memory Bitwarden session key has one owner.
actor PCodeCredentialService {
    static let shared = PCodeCredentialService()

    private static let searchDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "~/.local/bin",
        "~/.local/share/mise/shims",
        "~/.asdf/shims",
        "/usr/bin",
    ]
    /// `op` may wait on a Touch ID prompt, so it gets longer than `bw`.
    private static let onePasswordTimeout: TimeInterval = 90
    private static let bitwardenTimeout: TimeInterval = 45

    private var bitwardenSession: String? = ProcessInfo.processInfo.environment["BW_SESSION"]

    /// Providers whose CLI is installed, in display order.
    nonisolated static func availableProviders() -> [PCodeCredentialProviderKind] {
        PCodeCredentialProviderKind.allCases.filter { executableURL(for: $0) != nil }
    }

    func listItems(_ provider: PCodeCredentialProviderKind, pageURL: URL) async throws -> [PCodeCredentialItem] {
        switch provider {
        case .onePassword:
            let output = try await run(.onePassword, ["item", "list", "--categories", "Login", "--format", "json"])
            return try PCodeCredentialParser.onePasswordList(output, pageURL: pageURL)
        case .bitwarden:
            try await requireUnlockedBitwarden()
            // Scheme and host only: a full URL can carry OAuth codes or reset tokens, and
            // argv is visible to `ps`.
            let output = try await run(.bitwarden, ["list", "items", "--url", Self.siteOnly(pageURL)])
            return try PCodeCredentialParser.bitwardenList(output, pageURL: pageURL)
        }
    }

    /// Fetches secrets for `item`, re-checking the item's saved URLs against `pageURL`.
    func fetchSecret(_ item: PCodeCredentialItem, pageURL: URL, includeTOTP: Bool) async throws -> PCodeCredentialSecret {
        switch item.provider {
        case .onePassword:
            let output = try await run(.onePassword, ["item", "get", item.itemID, "--format", "json"])
            let parsed = try PCodeCredentialParser.onePasswordItem(output)
            guard PCodeCredentialMatcher.matchesAny(parsed.urls, pageURL: pageURL) else {
                throw PCodeCredentialError.itemDoesNotMatchPage
            }
            var secret = parsed.secret
            if !includeTOTP { secret.totp = "" }
            return secret
        case .bitwarden:
            try await requireUnlockedBitwarden()
            let output = try await run(.bitwarden, ["get", "item", item.itemID])
            let parsed = try PCodeCredentialParser.bitwardenItem(output)
            guard PCodeCredentialMatcher.matchesAny(parsed.urls, pageURL: pageURL) else {
                throw PCodeCredentialError.itemDoesNotMatchPage
            }
            var secret = parsed.secret
            if includeTOTP && parsed.hasTOTP {
                let code = try await run(.bitwarden, ["get", "totp", item.itemID])
                secret.totp = String(decoding: code, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return secret
        }
    }

    /// Unlocks Bitwarden with the master password, passed through the environment (never argv),
    /// and keeps only the resulting session key, in memory.
    @discardableResult
    func unlockBitwarden(password: String) async throws -> String {
        let output = try await run(
            .bitwarden,
            ["unlock", "--passwordenv", "PCODE_BW_PASSWORD", "--raw"],
            extraEnvironment: ["PCODE_BW_PASSWORD": password],
            includeSession: false
        )
        let session = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isEmpty else { throw PCodeCredentialError.invalidOutput(.bitwarden) }
        bitwardenSession = session
        return session
    }

    /// Uses a session key restored from the Keychain (after Touch ID). The next `bw status`
    /// decides whether it still works.
    func useBitwardenSession(_ session: String) {
        bitwardenSession = session
    }

    private func requireUnlockedBitwarden() async throws {
        let output = try await run(.bitwarden, ["status"])
        switch PCodeCredentialParser.bitwardenStatus(output) {
        case "unlocked": return
        case "unauthenticated": throw PCodeCredentialError.bitwardenLoggedOut
        case "locked":
            bitwardenSession = nil
            throw PCodeCredentialError.bitwardenLocked
        default: throw PCodeCredentialError.invalidOutput(.bitwarden)
        }
    }

    private func run(
        _ provider: PCodeCredentialProviderKind,
        _ arguments: [String],
        extraEnvironment: [String: String] = [:],
        includeSession: Bool = true
    ) async throws -> Data {
        guard let executable = Self.executableURL(for: provider) else {
            throw PCodeCredentialError.notInstalled(provider)
        }
        var environment = ProcessInfo.processInfo.environment
        // GUI apps don't inherit the login shell's PATH, and Homebrew's `bw` is a node script.
        let extraPath = Self.searchDirectories.map { NSString(string: $0).expandingTildeInPath }
        environment["PATH"] = (extraPath + [environment["PATH"] ?? ""]).joined(separator: ":")
        var args = arguments
        if provider == .bitwarden {
            args.append("--nointeraction")
            environment.removeValue(forKey: "BW_SESSION")
            if includeSession, let session = bitwardenSession {
                environment["BW_SESSION"] = session
            }
        }
        for (key, value) in extraEnvironment {
            environment[key] = value
        }
        let timeout = provider == .onePassword ? Self.onePasswordTimeout : Self.bitwardenTimeout
        let result = try await PCodeCredentialProcess.run(
            executable: executable,
            arguments: args,
            environment: environment,
            timeout: timeout
        )
        if result.timedOut {
            throw PCodeCredentialError.timedOut(provider)
        }
        guard result.status == 0 else {
            throw PCodeCredentialError.commandFailed(provider, Self.summarize(stderr: result.stderr))
        }
        return result.stdout
    }

    nonisolated static func siteOnly(_ url: URL) -> String {
        var components = URLComponents()
        components.scheme = url.scheme
        components.host = url.host
        components.port = url.port
        return components.string ?? ""
    }

    nonisolated static func executableURL(for provider: PCodeCredentialProviderKind) -> URL? {
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in searchDirectories + pathDirs {
            let path = (NSString(string: dir).expandingTildeInPath as NSString).appendingPathComponent(provider.rawValue)
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// First meaningful stderr line, without 1Password's `[ERROR] date time` prefix.
    nonisolated static func summarize(stderr: String) -> String {
        let line = stderr
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "command failed"
        let stripped = line.replacingOccurrences(
            of: #"^\[ERROR\]\s+\S+\s+\S+\s+"#,
            with: "",
            options: .regularExpression
        )
        return stripped.count > 200 ? String(stripped.prefix(200)) + "…" : stripped
    }
}

/// Blocking `Process` wrapper run off the main thread, with a kill timer.
enum PCodeCredentialProcess {
    struct Result: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: String
        let timedOut: Bool
    }

    /// Resumes the caller exactly once, from whichever of the exit or timeout paths gets there first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result, Error>?

        init(_ continuation: CheckedContinuation<Result, Error>) {
            self.continuation = continuation
        }

        func finish(_ outcome: Swift.Result<Result, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(with: outcome)
        }
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                do {
                    try process.run()
                } catch {
                    once.finish(.failure(error))
                    return
                }

                // On timeout, answer the caller right away: a child that ignores SIGTERM, or a
                // grandchild holding the pipes open, must not leave Fill stuck. SIGKILL follows.
                let pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    process.terminate()
                    once.finish(.success(Result(status: -1, stdout: Data(), stderr: "", timedOut: true)))
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { kill(pid, SIGKILL) }
                    }
                }

                // Drain stderr concurrently so a chatty CLI can't fill the pipe and deadlock.
                let errBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                group.wait()
                once.finish(.success(Result(
                    status: process.terminationStatus,
                    stdout: outData,
                    stderr: String(decoding: errBox.data, as: UTF8.self),
                    timedOut: false
                )))
            }
        }
    }
}

/// Native secure prompt for the Bitwarden master password.
@MainActor
enum PCodeBitwardenUnlockPrompt {
    /// Returns the password and the Touch ID checkbox: `true`/`false` when it was shown, `nil`
    /// when Touch ID isn't available right now (so an existing saved unlock is left alone).
    static func askForPassword() -> (password: String, rememberWithTouchID: Bool?)? {
        let touchID = PCodeBitwardenTouchID.isAvailable
        let alert = NSAlert()
        alert.messageText = "Unlock Bitwarden"
        alert.informativeText = touchID
            ? "Enter your Bitwarden master password. The agent never sees it. Pcode never stores it; with Touch ID on, it keeps the unlocked session key in your Keychain instead."
            : "Enter your Bitwarden master password. Pcode keeps the session key in memory only and never shows it to the agent."
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if touchID {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Unlock with Touch ID next time"
            alert.suppressionButton?.state = .on
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let password = field.stringValue
        guard !password.isEmpty else { return nil }
        return (password, touchID ? alert.suppressionButton?.state == .on : nil)
    }
}
