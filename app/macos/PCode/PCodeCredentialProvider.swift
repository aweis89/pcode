import Foundation

/// Password managers the side-pane browser can fill from. Each is driven through its CLI so the
/// app never needs an extension API: `op` unlocks through the 1Password desktop app (Touch ID),
/// `bw` unlocks through Bitwarden Desktop biometrics (CLI 2026.10.0+),
/// keeping the resulting session key in memory only.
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
/// ignored when the remainder is a full domain). An `https` item never fills an `http` page, a
/// port saved on the item must match, and a bare registry public suffix such as `com` or `co.uk`
/// never matches anything.
enum PCodeCredentialMatcher {
    static func matches(itemURL raw: String, pageURL: URL) -> Bool {
        guard let pageScheme = pageURL.scheme?.lowercased(),
              pageScheme == "http" || pageScheme == "https",
              let rawPageHost = pageURL.host,
              !rawPageHost.isEmpty
        else { return false }
        let pageHost = PCodeDomainSuffix.normalize(rawPageHost)
        guard !pageHost.isEmpty else { return false }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let hasScheme = trimmed.contains("://")
        guard let itemURL = URL(string: hasScheme ? trimmed : "https://" + trimmed),
              let rawItemHost = itemURL.host,
              !rawItemHost.isEmpty
        else { return false }

        // A saved URL without a scheme counts as https: only an explicit `http://` item may
        // fill a plain-http page.
        let itemScheme = itemURL.scheme?.lowercased() ?? ""
        guard itemScheme == "http" || itemScheme == "https" else { return false }
        if itemScheme == "https" && pageScheme != "https" { return false }
        if let itemPort = itemURL.port, itemPort != effectivePort(pageURL) {
            return false
        }
        let itemHost = normalizedHostForMatching(rawItemHost)
        guard itemHost.contains(".") || itemHost == "localhost" else { return false }
        guard !PCodeDomainSuffix.isRegistryPublicSuffix(itemHost) else { return false }
        return pageHost == itemHost || pageHost.hasSuffix("." + itemHost)
    }

    static func matchesAny(_ urls: [String], pageURL: URL) -> Bool {
        urls.contains { matches(itemURL: $0, pageURL: pageURL) }
    }

    /// True when `raw` matches `pageURL` via a host that has at least one tenant label
    /// (i.e. `itemHost` is not itself a bare shared-hosting suffix such as `vercel.app` or
    /// `github.io`). Bare shared-hosting entries still appear in the picker so the user can
    /// confirm explicitly, but never silently auto-fill.
    static func matchesForSilentAutofill(itemURL raw: String, pageURL: URL) -> Bool {
        guard matches(itemURL: raw, pageURL: pageURL),
              let host = normalizedItemHost(raw)
        else { return false }
        return !PCodeDomainSuffix.isSharedHostingSuffix(host)
    }

    static func matchesAnyForSilentAutofill(_ urls: [String], pageURL: URL) -> Bool {
        urls.contains { matchesForSilentAutofill(itemURL: $0, pageURL: pageURL) }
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
              let host = url.host,
              !host.isEmpty
        else { return nil }
        let normalized = PCodeDomainSuffix.normalize(host)
        return normalized.isEmpty ? nil : normalized
    }

    /// Saved item host as used by `matches(itemURL:pageURL:)`: normalized, with a leading `www.`
    /// removed only when the remainder is neither a registry public suffix nor a shared host.
    static func normalizedItemHost(_ raw: String) -> String? {
        savedHost(raw).map(normalizedHostForMatching)
    }

    static func strippingWWW(_ host: String) -> String {
        let lower = PCodeDomainSuffix.normalize(host)
        guard lower.hasPrefix("www.") else { return lower }
        let stripped = String(lower.dropFirst(4))
        if stripped.contains("."),
           !PCodeDomainSuffix.isRegistryPublicSuffix(stripped),
           !PCodeDomainSuffix.isSharedHostingSuffix(stripped) {
            return stripped
        }
        return lower
    }

    private static func normalizedHostForMatching(_ host: String) -> String {
        strippingWWW(host)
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
    static func bitwardenList(_ data: Data, pageURL: URL, embedded: Bool = false) throws -> [PCodeCredentialItem] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PCodeCredentialError.invalidOutput(.bitwarden)
        }
        return rows.compactMap { row in
            guard let id = row["id"] as? String,
                  let login = row["login"] as? [String: Any]
            else { return nil }
            let urls = bitwardenURIs(login, pageURL: pageURL, embedded: embedded)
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
    static func bitwardenItem(_ data: Data, pageURL: URL, embedded: Bool = false) throws -> (secret: PCodeCredentialSecret, urls: [String], hasTOTP: Bool) {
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
        return (secret, bitwardenURIs(login, pageURL: pageURL, embedded: embedded), hasTOTP)
    }

    /// `bw status` -> `locked`, `unlocked`, or `unauthenticated`.
    static func bitwardenStatus(_ data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["status"] as? String
    }

    /// Extracts a user-facing reason from `bw unlock --raw` stderr when native desktop
    /// biometric unlock fails. Returns `nil` when stderr only contains Node runtime warnings or
    /// the `inquirer` / readline crash from falling through to the password prompt with `/dev/null`.
    static func bitwardenBiometricFallbackReason(stderr: String) -> String? {
        let stripped = stderr.replacingOccurrences(
            of: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#,
            with: "",
            options: .regularExpression
        )
        let lines = stripped
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines {
            // Once `bw` falls through to the interactive prompt on `/dev/null`, everything from
            // that line onward is inquirer/Node readline crash noise.
            if line == "Unlocking with biometrics..." { continue }
            if line.contains("? Master password:")
                || line.contains("node:internal/readline")
                || line.contains("ERR_USE_AFTER_CLOSE")
                || line.contains("ExitPromptError")
            {
                break
            }
            // Skip Node runtime warnings (e.g. `(node:12345) [DEP0040] DeprecationWarning: ...`).
            if line.range(of: #"^\(node:\d+\)\s"#, options: .regularExpression) != nil
                || line.hasPrefix("(Use `node --trace-")
            {
                continue
            }
            return PCodeCredentialService.summarize(stderr: line)
        }
        return nil
    }

    /// The CLI filters items, not the individual URIs returned for each item. Reapply
    /// each URI's policy at lookup and again on the fresh item before releasing a secret.
    /// Always intersect this with our own host, scheme, port and public suffix checks.
    private static func bitwardenURIs(_ login: [String: Any], pageURL: URL, embedded: Bool) -> [String] {
        ((login["uris"] as? [[String: Any]]) ?? []).compactMap { record in
            guard let uri = record["uri"] as? String,
                  PCodeCredentialMatcher.matches(itemURL: uri, pageURL: pageURL) else { return nil }
            guard let raw = record["match"], !(raw is NSNull) else { return uri }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let mode = raw as? Int else { return nil }
            switch mode {
            case 0: return uri // Domain
            case 1: // Host is stricter than our normal www/subdomain matching.
                let saved = URL(string: uri.contains("://") ? uri : "https://" + uri)
                guard let saved, saved.host?.lowercased() == pageURL.host?.lowercased(),
                      saved.port == pageURL.port else { return nil }
                return uri
            // A frame reports only its trusted origin. Never treat the synthetic "/"
            // as its actual path. Do not pass the full URL to the CLI in argv either.
            case 2: return !embedded && pageURL.absoluteString.hasPrefix(uri) ? uri : nil
            case 3: return !embedded && pageURL.absoluteString == uri ? uri : nil
            default: return nil // Regular expressions, Never and unknown modes fail closed.
            }
        }
    }
}

/// Parsed `bw --version` string used to tell whether the installed CLI supports native desktop
/// biometric unlock (`2026.10.0+`, paired with Bitwarden Desktop `2026.9.0+`).
struct PCodeBitwardenVersion: Comparable, Equatable, Sendable {
    static let minimumBiometric = PCodeBitwardenVersion(major: 2026, minor: 10, patch: 0, raw: "2026.10.0")

    let major: Int
    let minor: Int
    let patch: Int
    let raw: String

    init(major: Int, minor: Int, patch: Int, raw: String) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.raw = raw
    }

    init?(parsing output: String) {
        guard let token = output
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init),
            !token.isEmpty
        else { return nil }

        let stripped = (token.hasPrefix("v") || token.hasPrefix("V")) ? String(token.dropFirst()) : token
        guard let coreSub = stripped.split(
            maxSplits: 1,
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "-" || $0 == "+" }
        ).first, !coreSub.isEmpty else {
            return nil
        }
        let segments = coreSub.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 2 || segments.count == 3 else { return nil }
        var parts: [Int] = []
        parts.reserveCapacity(segments.count)
        for segment in segments {
            guard !segment.isEmpty,
                  segment.allSatisfy(\.isASCII),
                  segment.allSatisfy(\.isNumber),
                  let value = Int(segment)
            else { return nil }
            parts.append(value)
        }
        self.major = parts[0]
        self.minor = parts[1]
        self.patch = parts.count == 3 ? parts[2] : 0
        self.raw = stripped
    }

    var supportsBiometricUnlock: Bool {
        self >= Self.minimumBiometric
    }

    static func == (lhs: PCodeBitwardenVersion, rhs: PCodeBitwardenVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) == (rhs.major, rhs.minor, rhs.patch)
    }

    static func < (lhs: PCodeBitwardenVersion, rhs: PCodeBitwardenVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// Outcome of attempting native Bitwarden Desktop biometric unlock via `bw unlock --raw`.
enum PCodeBitwardenBiometricResult: Equatable, Sendable {
    case unlocked
    case unsupportedVersion(String)
    case unavailable(String?)

    var failureMessage: String? {
        switch self {
        case .unlocked: return nil
        case .unsupportedVersion(let version):
            return "Update Bitwarden CLI from \(version) to \(PCodeBitwardenVersion.minimumBiometric.raw)+ for Touch ID, or sign in manually."
        case .unavailable(let detail):
            let reason = detail ?? "Touch ID didn’t unlock the vault. Check the account and Touch ID settings in Bitwarden Desktop."
            return "\(reason) Retry Fill or sign in manually."
        }
    }
}

/// One user-initiated Fill. Only its account picker can retain this service between
/// lookup and fill. Neither other browser profiles nor a later Fill share its unlock.
actor PCodeCredentialService {
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    private static let searchDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "~/.local/bin",
        "~/.local/share/mise/shims",
        "~/.asdf/shims",
        "/usr/bin",
    ]
    /// `op` and biometric `bw unlock` may wait on a Touch ID prompt, so they get longer than
    /// ordinary `bw` queries.
    private static let onePasswordTimeout: TimeInterval = 90
    private static let bitwardenTimeout: TimeInterval = 45
    private static let bitwardenVersionTimeout: TimeInterval = 10
    private static let bitwardenBiometricTimeout: TimeInterval = 90

    private var bitwardenSession: String?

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
            return try PCodeCredentialParser.bitwardenList(output, pageURL: pageURL, embedded: embedded)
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
            let parsed = try PCodeCredentialParser.bitwardenItem(output, pageURL: pageURL, embedded: embedded)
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

    /// Attempts native biometric unlock via Bitwarden Desktop (`bw unlock --raw`,
    /// available in Bitwarden CLI 2026.10.0+ with Bitwarden Desktop 2026.9.0+).
    /// Don't share a biometric result between panes or leave simultaneous prompts ambiguous.
    @MainActor private static var prompting = false

    @MainActor func tryUnlockBitwardenWithBiometrics() async -> PCodeBitwardenBiometricResult {
        guard !Self.prompting else { return .unavailable("Another Bitwarden unlock is in progress.") }
        Self.prompting = true
        defer { Self.prompting = false }
        return await performBitwardenBiometricUnlock()
    }

    private func performBitwardenBiometricUnlock() async -> PCodeBitwardenBiometricResult {
        do {
            if let version = try await bitwardenVersion(), !version.supportsBiometricUnlock {
                return .unsupportedVersion(version.raw)
            }
        } catch PCodeCredentialError.timedOut {
            return .unavailable("Bitwarden CLI did not respond in time.")
        } catch PCodeCredentialError.notInstalled {
            return .unavailable(nil)
        } catch {
            // Version check failed for another reason; still try native unlock.
        }
        guard let executable = Self.executableURL(for: .bitwarden) else {
            return .unavailable(nil)
        }
        return await unlockWithDesktop(using: executable)
    }

    func unlockWithDesktop(using executable: URL) async -> PCodeBitwardenBiometricResult {
        // `--quiet` suppresses even a successful --raw session on stdout. The
        // biometric progress line goes to stderr, which is captured separately.
        let prepared = prepareCommand(
            .bitwarden,
            ["unlock", "--raw"],
            includeSession: false,
            noInteraction: false
        )
        do {
            let result = try await PCodeCredentialProcess.run(
                executable: executable,
                arguments: prepared.arguments,
                environment: prepared.environment,
                timeout: Self.bitwardenBiometricTimeout
            )
            if result.timedOut {
                return .unavailable("Bitwarden Desktop Touch ID timed out.")
            }
            let session = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if result.status == 0, !session.isEmpty, !session.contains(where: \.isWhitespace) {
                bitwardenSession = session
                return .unlocked
            }
            if result.status == 0 {
                return .unavailable("Bitwarden CLI returned no usable unlock session.")
            }
            return .unavailable(PCodeCredentialParser.bitwardenBiometricFallbackReason(stderr: result.stderr))
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    private func bitwardenVersion() async throws -> PCodeBitwardenVersion? {
        let output = try await run(
            .bitwarden,
            ["--version"],
            includeSession: false,
            timeoutOverride: Self.bitwardenVersionTimeout
        )
        return PCodeBitwardenVersion(parsing: String(decoding: output, as: UTF8.self))
    }

    private func requireUnlockedBitwarden() async throws {
        let usedSession = bitwardenSession
        let output = try await run(.bitwarden, ["status"])
        switch PCodeCredentialParser.bitwardenStatus(output) {
        case "unlocked": return
        case "unauthenticated": throw PCodeCredentialError.bitwardenLoggedOut
        case "locked":
            if bitwardenSession == usedSession {
                bitwardenSession = nil
            }
            throw PCodeCredentialError.bitwardenLocked
        default: throw PCodeCredentialError.invalidOutput(.bitwarden)
        }
    }

    /// Do not pass an inherited vault session to another manager, or let development
    /// Node settings disable TLS validation or preload scripts into the Bitwarden CLI.
    nonisolated static func cliEnvironment(_ inherited: [String: String]) -> [String: String] {
        var environment = inherited
        for key in inherited.keys where key.hasPrefix("OP_SESSION_") || [
            "BW_SESSION", "BW_PASSWORD", "BW_CLIENTSECRET", "BW_QUIET", "BW_RESPONSE", "BW_CLEANEXIT", "BW_RAW",
            "OP_SESSION", "OP_SERVICE_ACCOUNT_TOKEN",
            "OP_CONNECT_TOKEN", "NODE_TLS_REJECT_UNAUTHORIZED", "NODE_OPTIONS", "NODE_PATH",
        ].contains(key) {
            environment.removeValue(forKey: key)
        }
        return environment
    }

    private func prepareCommand(
        _ provider: PCodeCredentialProviderKind,
        _ arguments: [String],
        includeSession: Bool,
        noInteraction: Bool
    ) -> (arguments: [String], environment: [String: String]) {
        var environment = Self.cliEnvironment(ProcessInfo.processInfo.environment)
        // GUI apps don't inherit the login shell's PATH, and Homebrew's `bw` is a node script.
        let extraPath = Self.searchDirectories.map { NSString(string: $0).expandingTildeInPath }
        environment["PATH"] = (extraPath + [environment["PATH"] ?? ""]).joined(separator: ":")
        var args = arguments
        if provider == .bitwarden {
            environment.removeValue(forKey: "FORCE_COLOR")
            environment["NO_COLOR"] = "1"
            if noInteraction {
                args.append("--nointeraction")
            } else {
                // `bw unlock` skips desktop biometric IPC when BW_NOINTERACTION=true.
                environment.removeValue(forKey: "BW_NOINTERACTION")
            }
            if includeSession, let session = bitwardenSession {
                environment["BW_SESSION"] = session
            }
        }
        return (args, environment)
    }

    private func run(
        _ provider: PCodeCredentialProviderKind,
        _ arguments: [String],
        includeSession: Bool = true,
        timeoutOverride: TimeInterval? = nil
    ) async throws -> Data {
        guard let executable = Self.executableURL(for: provider) else {
            throw PCodeCredentialError.notInstalled(provider)
        }
        let prepared = prepareCommand(
            provider,
            arguments,
            includeSession: includeSession,
            noInteraction: true
        )
        let timeout = timeoutOverride ?? (provider == .onePassword ? Self.onePasswordTimeout : Self.bitwardenTimeout)
        let result = try await PCodeCredentialProcess.run(
            executable: executable,
            arguments: prepared.arguments,
            environment: prepared.environment,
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
