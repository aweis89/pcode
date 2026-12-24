import Combine
import Foundation
import WebKit

// Settings for the side-pane browser: profiles, which sites the agent may open,
// and the address bar's search engine. One `Codable` value lives in
// `UserDefaults` under `PCodeBrowserSettings`; `BrowserSettingsStore.shared`
// is the app-wide observable copy that the Settings window edits.
// dev/agentic-browser-plan.md ("v2.5") is the shared design.

// MARK: - Profiles

/// A set of cookies, storage and history that tabs share. Each tab belongs to
/// one profile, fixed when the tab is created.
struct BrowserProfile: Codable, Equatable, Identifiable, Sendable {
    /// The built-in profile's fixed id. It uses `WKWebsiteDataStore.default()`
    /// and can't be deleted.
    static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-00000000D3FA")!
    static let defaultProfile = BrowserProfile(id: defaultID, name: "Default")

    var id: UUID
    var name: String
    /// When false, every agent action on this profile's tabs fails and the
    /// agent can't open or switch to tabs in it.
    var allowAgent: Bool = true

    var isDefault: Bool { id == Self.defaultID }

    init(id: UUID = UUID(), name: String, allowAgent: Bool = true) {
        self.id = id
        self.name = name
        self.allowAgent = allowAgent
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Profile"
        allowAgent = try container.decodeIfPresent(Bool.self, forKey: .allowAgent) ?? true
    }
}

// MARK: - Trusted sites

/// Which hosts the agent may open without asking. Only navigations the agent
/// causes are checked; the user's own navigations never are.
///
/// Entries are normalized hosts (`normalizedEntry(_:)`): an entry
/// `example.com` matches `example.com` and any subdomain (`a.b.example.com`),
/// never a lookalike (`evil-example.com`, `example.com.evil.net`). `blocked`
/// beats `trusted` when both match. `localhost`, `127.0.0.1` and `::1` are
/// always allowed.
struct BrowserTrust: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
        /// Ask before any host not in `trusted` (and any `blocked` host).
        case defaultUntrusted
        /// Allow everything except `blocked` hosts, which ask.
        case defaultTrusted

        var id: String { rawValue }

        var label: String {
            switch self {
            case .defaultUntrusted: return "Ask for New Sites"
            case .defaultTrusted: return "Allow All but Blocked"
            }
        }
    }

    enum Decision: Equatable, Sendable {
        case allowed
        /// Ask the user: Allow Once / Always Allow / Block.
        case prompt
    }

    static let alwaysAllowedHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]

    var mode: Mode = .defaultUntrusted
    var trusted: [String] = []
    var blocked: [String] = []

    init(mode: Mode = .defaultUntrusted, trusted: [String] = [], blocked: [String] = []) {
        self.mode = mode
        self.trusted = trusted
        self.blocked = blocked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? container.decodeIfPresent(Mode.self, forKey: .mode)) ?? .defaultUntrusted
        trusted = try container.decodeIfPresent([String].self, forKey: .trusted) ?? []
        blocked = try container.decodeIfPresent([String].self, forKey: .blocked) ?? []
    }

    /// Whether the agent may open `host` (a URL's `host`, brackets optional
    /// for IPv6) without asking. A missing or empty host prompts.
    func decision(forHost host: String?) -> Decision {
        guard let host = host.map(Self.normalizedHost), !host.isEmpty else { return .prompt }
        if Self.alwaysAllowedHosts.contains(host) { return .allowed }
        if Self.list(blocked, matches: host) { return .prompt }
        if mode == .defaultTrusted { return .allowed }
        return Self.list(trusted, matches: host) ? .allowed : .prompt
    }

    /// Schemes that load in-page content with no host and no local file access,
    /// safe for top-frame navigation without prompting. `data:` is intentionally
    /// excluded for top-frame loads (it can carry arbitrary HTML/JS) and is only
    /// allowed unconditionally for subframes and subresources.
    static let hostlessSchemes: Set<String> = ["about", "blob"]

    /// The URL whose host a document is judged by. A `blob:` URL carries the
    /// origin that made it (`blob:https://example.com/<uuid>`), and an
    /// `about:blank` / `about:srcdoc` document inherits its creator's origin,
    /// passed as `origin` when known. Anything else is judged as itself, as
    /// is a blob or about document with an opaque origin.
    static func trustURL(for url: URL, origin: URL? = nil) -> URL {
        switch url.scheme?.lowercased() {
        case "blob":
            let inner = String(url.absoluteString.dropFirst("blob:".count))
            if let innerURL = URL(string: inner), innerURL.host?.isEmpty == false { return innerURL }
            return url
        case "about":
            if let origin, origin.host?.isEmpty == false { return origin }
            return url
        default:
            return url
        }
    }

    /// `decision(forHost:)` for a URL. `about:` and opaque `blob:` documents are
    /// allowed; a `blob:` URL with an origin is judged by that origin's host (see
    /// `trustURL`). `data:` loads are allowed for subframes/subresources
    /// (`isMainFrame == false`), while main-frame `data:` navigations prompt.
    /// `file:` and any other scheme (app links like `vscode:`) prompt, since they
    /// read local files or leave the browser. Check WebKit's canonical
    /// `navigationAction.request.url`, not the agent's raw string, so parsing
    /// quirks (`\`, numeric IPs) can't diverge.
    func decision(for url: URL, isMainFrame: Bool = true) -> Decision {
        let url = Self.trustURL(for: url)
        guard let scheme = url.scheme?.lowercased() else { return .prompt }
        if Self.hostlessSchemes.contains(scheme) { return .allowed }
        if scheme == "data", !isMainFrame { return .allowed }
        guard scheme == "http" || scheme == "https" else { return .prompt }
        return decision(forHost: url.host)
    }

    /// True if `host` is `entry` or one of its subdomains. IP entries match
    /// only exactly, so `0.1` can't cover `10.0.0.1`. Bare registry public
    /// suffixes and non-wildcard shared hosting suffixes never match.
    static func host(_ host: String, matches entry: String) -> Bool {
        let host = normalizedHost(host)
        guard let entry = normalizedEntry(entry) else { return false }
        if entry.hasPrefix("*.") {
            let base = String(entry.dropFirst(2))
            return host == base || host.hasSuffix("." + base)
        }
        if host == entry { return true }
        if isIPLiteral(entry) { return false }
        return host.hasSuffix("." + entry)
    }

    private static func list(_ entries: [String], matches host: String) -> Bool {
        entries.contains { Self.host(host, matches: $0) }
    }

    static func isIPLiteral(_ host: String) -> Bool {
        host.contains(":") || host.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    /// A URL host as compared: lowercased, without IPv6 brackets or a trailing dot.
    static func normalizedHost(_ host: String) -> String {
        var host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// What the user typed into a trusted or blocked list, reduced to a host:
    /// `https://www.Example.com:8443/path` and `*.example.com` both become
    /// `example.com`. Strips a scheme, user info, path, query, fragment, port,
    /// a leading `*.` and a leading `www.` (an entry already covers its
    /// subdomains, so `www.` would only narrow it by accident). Returns nil
    /// for input with no usable host, for non-ASCII hosts (WebKit reports
    /// IDNs as punycode, so enter the `xn--` form), for registry public
    /// suffixes (`com`, `co.uk`, `*.co.uk`), and for bare shared-hosting
    /// suffixes (`vercel.app`, `github.io`) unless opted in with an explicit
    /// `*.` wildcard (`*.vercel.app`).
    static func normalizedEntry(_ raw: String) -> String? {
        guard let host = normalizedEntryAllowingWWW(raw, allowSharedHostWildcard: true) else { return nil }
        if host.hasPrefix("www.") {
            let stripped = String(host.dropFirst(4))
            if stripped.contains("."),
               !DomainSuffix.isRegistryPublicSuffix(stripped),
               !DomainSuffix.isSharedHostingSuffix(stripped) {
                return stripped
            }
        }
        return host
    }

    /// A prompt's host as Always Allow stores it: exactly what the user saw
    /// (`www.foo.com` stays `www.foo.com`), plus its subdomains. Rejects
    /// registry public suffixes and bare shared-hosting suffixes.
    static func exactEntry(forHost host: String) -> String? {
        normalizedEntryAllowingWWW(host, allowSharedHostWildcard: false)
    }

    private static func normalizedEntryAllowingWWW(_ raw: String, allowSharedHostWildcard: Bool) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        if let end = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<end]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if text.hasPrefix("[") {
            // [v6] or [v6]:port
            guard let close = text.firstIndex(of: "]") else { return nil }
            text = String(text[text.index(after: text.startIndex)..<close])
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            let port = text[text.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            text = String(text[..<colon])
        }
        var hadWildcard = false
        while text.hasPrefix("*.") {
            hadWildcard = true
            text.removeFirst(2)
        }
        while text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty, !text.hasPrefix("."), !text.contains(where: \.isWhitespace),
              !text.contains(".."), !text.contains("*"), text.allSatisfy(\.isASCII) else { return nil }
        if !text.contains("."), !text.contains(":"), text != "localhost" { return nil }
        if DomainSuffix.isRegistryPublicSuffix(text) { return nil }
        if DomainSuffix.isSharedHostingSuffix(text) {
            guard allowSharedHostWildcard && hadWildcard else { return nil }
            return "*." + text
        }
        return text
    }
}

// MARK: - Search

/// The address bar's search engine: a preset, or a custom URL template whose
/// `%s` is replaced by the percent-encoded query.
struct BrowserSearchEngine: Codable, Equatable, Sendable {
    enum Preset: String, Codable, CaseIterable, Identifiable, Sendable {
        case google, duckDuckGo, bing, kagi, custom

        var id: String { rawValue }

        var label: String {
            switch self {
            case .google: return "Google"
            case .duckDuckGo: return "DuckDuckGo"
            case .bing: return "Bing"
            case .kagi: return "Kagi"
            case .custom: return "Custom"
            }
        }

        /// The preset's template; nil for `.custom`.
        var template: String? {
            switch self {
            case .google: return "https://www.google.com/search?q=%s"
            case .duckDuckGo: return "https://duckduckgo.com/?q=%s"
            case .bing: return "https://www.bing.com/search?q=%s"
            case .kagi: return "https://kagi.com/search?q=%s"
            case .custom: return nil
            }
        }
    }

    static let placeholder = "%s"

    var preset: Preset = .google
    /// Kept while another preset is chosen, so switching back restores it.
    var customTemplate: String = ""

    init(preset: Preset = .google, customTemplate: String = "") {
        self.preset = preset
        self.customTemplate = customTemplate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        preset = (try? container.decodeIfPresent(Preset.self, forKey: .preset)) ?? .google
        customTemplate = try container.decodeIfPresent(String.self, forKey: .customTemplate) ?? ""
    }

    /// Why `template` can't be used, or nil if it can: it must contain `%s`
    /// and be an http(s) URL with a host.
    static func validationError(forTemplate template: String) -> String? {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a URL with %s where the search terms go." }
        guard trimmed.contains(placeholder) else { return "The URL must contain %s." }
        let sample = trimmed.replacingOccurrences(of: placeholder, with: "test")
        guard let components = URLComponents(string: sample),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return "The URL must start with http:// or https://."
        }
        return nil
    }

    /// The template searches use. An invalid custom template falls back to
    /// Google rather than breaking the address bar.
    var effectiveTemplate: String {
        if preset == .custom {
            let trimmed = customTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            return Self.validationError(forTemplate: trimmed) == nil
                ? trimmed : Preset.google.template!
        }
        return preset.template ?? Preset.google.template!
    }

    /// The results page for `query`, or nil if the query is blank.
    func searchURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: Self.queryAllowed) else {
            return nil
        }
        let fill = { (template: String) in
            URL(string: template.replacingOccurrences(of: Self.placeholder, with: encoded))
        }
        // A template that can't hold this query (`%s` in the host) uses Google.
        return fill(effectiveTemplate) ?? fill(Preset.google.template!)
    }

    /// RFC 3986 unreserved characters; everything else (`&`, `+`, `=`, `#`,
    /// spaces) is percent-encoded so it can't break the template's query.
    private static let queryAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
}

// MARK: - Address bar

/// What the address bar loads for typed input.
enum BrowserAddressBar {
    /// Schemes that load without `//` (`about:blank`). `javascript:` is
    /// deliberately missing: it searches instead of running.
    private static let opaqueSchemes: Set<String> = ["about", "data", "mailto", "file", "blob"]

    /// A URL to load, or a search for anything that doesn't look like one.
    ///
    /// Looks like a URL when it
    /// - has a scheme: `scheme://…`, or `about:`/`data:`/`mailto:`/`file:`/`blob:`;
    /// - is `localhost` (or `*.localhost`), an IPv4 address or a bracketed
    ///   IPv6 address, with an optional port and path; these default to http;
    /// - (without a scheme, input with `@` before the path always searches);
    /// - has no spaces and its host has a dot and doesn't end in a numeric
    ///   label (`3.14` searches); these default to https.
    ///
    /// Returns nil for blank input.
    static func destination(for input: String, engine: BrowserSearchEngine) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = url(for: text) { return url }
        return engine.searchURL(for: text)
    }

    /// The URL `text` (already trimmed) names, or nil if it should search.
    static func url(for text: String) -> URL? {
        if let scheme = explicitScheme(text) {
            guard !text.contains(where: \.isWhitespace) else { return nil }
            if scheme == "javascript" { return nil }
            return URL(string: text)
        }
        guard !text.contains(where: \.isWhitespace) else { return nil }
        let authorityEnd = text.firstIndex(where: { "/?#".contains($0) }) ?? text.endIndex
        let authority = String(text[..<authorityEnd])
        // `me@example.com` is an email to search for, and `x@evil.com` the
        // userinfo trick; neither should load as a URL.
        guard !authority.contains("@"), let host = hostOf(authority: authority) else { return nil }
        if isLocal(host) { return URL(string: "http://" + text) }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty),
              let last = labels.last, !last.allSatisfy(\.isNumber) else { return nil }
        return URL(string: "https://" + text)
    }

    /// The lowercased scheme if `text` starts with one (`https://`, `about:`).
    /// `localhost:3000` has none: a port isn't a scheme.
    private static func explicitScheme(_ text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let scheme = text[..<colon].lowercased()
        guard let first = scheme.first, first.isASCII, first.isLetter,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
        else { return nil }
        if text[colon...].hasPrefix("://") { return scheme }
        return opaqueSchemes.contains(scheme) || scheme == "javascript" ? scheme : nil
    }

    /// The host in `host[:port]` or `[v6][:port]`, or nil if the port isn't numeric.
    private static func hostOf(authority: String) -> String? {
        var authority = Substring(authority)
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let host = authority[...close]
            let rest = authority[authority.index(after: close)...]
            guard rest.isEmpty || isPort(rest) else { return nil }
            return String(host).lowercased()
        }
        if let colon = authority.firstIndex(of: ":") {
            guard isPort(authority[colon...]) else { return nil }
            authority = authority[..<colon]
        }
        return authority.isEmpty ? nil : authority.lowercased()
    }

    /// `:` followed by 1-5 digits.
    private static func isPort(_ text: Substring) -> Bool {
        let digits = text.dropFirst()
        return text.first == ":" && (1...5).contains(digits.count) && digits.allSatisfy(\.isASCII)
            && digits.allSatisfy(\.isNumber)
    }

    static func isLocal(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || isIPv4(host) || isBracketedIPv6(host)
    }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber }
                && (Int(part) ?? 256) <= 255
        }
    }

    private static func isBracketedIPv6(_ host: String) -> Bool {
        guard host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 else { return false }
        let inner = host.dropFirst().dropLast()
        return inner.contains(":") && inner.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }
}

// MARK: - Link opening

/// Where web links clicked in a session (its transcript or terminal) open.
enum BrowserLinkTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The macOS default browser.
    case system
    /// A new tab of the clicking session, in the profile that session's project uses,
    /// shown where `SessionLinkMode` says.
    case pcode

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "Default Browser"
        case .pcode: return "Pcode Browser"
        }
    }

    /// Whether `url` is a web page that `.pcode` should keep in-app. Other
    /// schemes (`mailto:`, app links) always go to Launch Services.
    static func isWebLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false
    }
}

// MARK: - Settings

enum BrowserLoginChoice: String, Codable, CaseIterable, Sendable {
    case ask, bitwarden, onePassword, manual

    var label: String {
        switch self {
        case .ask: "Choose when filling"
        case .bitwarden: "Bitwarden"
        case .onePassword: "1Password"
        case .manual: "Manual sign-in only"
        }
    }

    func providers(available: [CredentialProviderKind]) -> [CredentialProviderKind] {
        switch self {
        case .ask: available
        case .bitwarden: available.filter { $0 == .bitwarden }
        case .onePassword: available.filter { $0 == .onePassword }
        case .manual: []
        }
    }
}

enum BrowserAddressPlacement: String, Codable, Sendable {
    // The old default "sidebar" was saved even without an explicit choice. Let it
    // decode through the automatic fallback; keep new explicit choices distinct.
    case automatic, alwaysSidebar, toolbar

    func usesSidebar(sidebarVisible: Bool, workspaceSplit: Bool, browserSplit: Bool, toolbarFits: Bool) -> Bool {
        guard sidebarVisible, !workspaceSplit, !browserSplit else { return false }
        return self == .alwaysSidebar || (self == .automatic && !toolbarFits)
    }
}

struct BrowserSettings: Codable, Equatable, Sendable {
    /// Always starts with the Default profile.
    var profiles: [BrowserProfile] = [.defaultProfile]
    /// A project's default profile for new tabs, by project path.
    var projectDefaults: [String: UUID] = [:]
    var trust = BrowserTrust()
    var searchEngine = BrowserSearchEngine()
    var addressPlacement: BrowserAddressPlacement = .automatic
    var openLinksIn: BrowserLinkTarget = .system
    /// Where a session's links show up when they open in Pcode Browser.
    var sessionLinks: SessionLinkMode = .automatic
    var cliFillEnabled = false
    var loginChoice: BrowserLoginChoice = .ask
    var effectiveLoginChoice: BrowserLoginChoice { cliFillEnabled ? loginChoice : .manual }
    /// Route terminal CLI URL openers (`$BROWSER` and an `open` PATH shim) into
    /// Pcode Browser when `openLinksIn == .pcode`.
    var routeTerminalOpen: Bool = false
    /// When idle Browser tabs close into the Archive.
    var autoArchive: BrowserAutoArchive = .twelveHours
    /// When idle Browser tabs unload their pages (also under memory pressure unless `.never`).
    var autoUnload: BrowserAutoUnload = .hour
    /// When true, human-initiated downloads save straight to ~/Downloads with unique names.
    /// Agent-triggered downloads always prompt with a save panel.
    var autoSaveDownloads: Bool = true
    var saveAgentHistory: Bool = false
    /// Built-in ad/tracker blocking toggle and per-site allowlist.
    var contentBlocking = BrowserContentBlocking()
    /// Darkens light websites while the browser is dark (`BrowserAdaptiveDark`).
    var adaptiveDarkMode = BrowserAdaptiveDarkMode()

    init(
        profiles: [BrowserProfile] = [.defaultProfile],
        projectDefaults: [String: UUID] = [:],
        trust: BrowserTrust = BrowserTrust(),
        searchEngine: BrowserSearchEngine = BrowserSearchEngine(),
        openLinksIn: BrowserLinkTarget = .system,
        routeTerminalOpen: Bool = false,
        autoArchive: BrowserAutoArchive = .twelveHours,
        autoUnload: BrowserAutoUnload = .hour,
        autoSaveDownloads: Bool = true,
        saveAgentHistory: Bool = false,
        contentBlocking: BrowserContentBlocking = BrowserContentBlocking()
    ) {
        self.profiles = profiles
        self.projectDefaults = projectDefaults
        self.trust = trust
        self.searchEngine = searchEngine
        self.openLinksIn = openLinksIn
        self.routeTerminalOpen = routeTerminalOpen
        self.autoArchive = autoArchive
        self.autoUnload = autoUnload
        self.autoSaveDownloads = autoSaveDownloads
        self.saveAgentHistory = saveAgentHistory
        self.contentBlocking = contentBlocking
        normalize()
    }

    /// Decodes one profile, or nothing if it's malformed, so one bad entry
    /// can't take the rest down with it.
    private struct LossyProfile: Decodable {
        let profile: BrowserProfile?
        init(from decoder: Decoder) throws { profile = try? BrowserProfile(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profiles = (try container.decodeIfPresent([LossyProfile].self, forKey: .profiles) ?? [])
            .compactMap(\.profile)
        projectDefaults = try container.decodeIfPresent([String: UUID].self, forKey: .projectDefaults) ?? [:]
        trust = try container.decodeIfPresent(BrowserTrust.self, forKey: .trust) ?? BrowserTrust()
        searchEngine = try container.decodeIfPresent(BrowserSearchEngine.self, forKey: .searchEngine)
            ?? BrowserSearchEngine()
        addressPlacement = (try? container.decode(BrowserAddressPlacement.self, forKey: .addressPlacement)) ?? .automatic
        openLinksIn = (try? container.decodeIfPresent(BrowserLinkTarget.self, forKey: .openLinksIn)) ?? .system
        sessionLinks = ((try? container.decodeIfPresent(SessionLinkMode.self, forKey: .sessionLinks)) ?? nil)
            ?? .automatic
        loginChoice = (try? container.decodeIfPresent(BrowserLoginChoice.self, forKey: .loginChoice)) ?? .ask
        // Older versions wrote .ask even for unrelated settings changes. Only a named
        // provider signals explicit CLI setup; a saved toggle always takes precedence.
        if container.contains(.cliFillEnabled) {
            cliFillEnabled = (try? container.decode(Bool.self, forKey: .cliFillEnabled)) ?? false
        } else {
            cliFillEnabled = loginChoice == .onePassword || loginChoice == .bitwarden
        }
        routeTerminalOpen = (try? container.decodeIfPresent(Bool.self, forKey: .routeTerminalOpen)) ?? false
        autoArchive = ((try? container.decodeIfPresent(BrowserAutoArchive.self, forKey: .autoArchive)) ?? nil)
            ?? .twelveHours
        autoUnload = ((try? container.decodeIfPresent(BrowserAutoUnload.self, forKey: .autoUnload)) ?? nil)
            ?? .hour
        autoSaveDownloads = (try? container.decodeIfPresent(Bool.self, forKey: .autoSaveDownloads)) ?? true
        saveAgentHistory = (try? container.decodeIfPresent(Bool.self, forKey: .saveAgentHistory)) ?? false
        contentBlocking = (try? container.decodeIfPresent(BrowserContentBlocking.self, forKey: .contentBlocking))
            ?? BrowserContentBlocking()
        adaptiveDarkMode = (try? container.decodeIfPresent(BrowserAdaptiveDarkMode.self, forKey: .adaptiveDarkMode))
            ?? BrowserAdaptiveDarkMode()
        normalize()
    }

    func profile(id: UUID) -> BrowserProfile? {
        profiles.first { $0.id == id }
    }

    /// The profile new tabs in `projectPath` use: its chosen default if that
    /// profile still exists, else Default.
    func defaultProfile(forProject projectPath: String?) -> BrowserProfile {
        if let projectPath, let id = projectDefaults[projectPath], let profile = profile(id: id) {
            return profile
        }
        return profile(id: BrowserProfile.defaultID) ?? .defaultProfile
    }

    /// Default first and exactly once, no duplicate ids, and no project
    /// defaults pointing at missing profiles.
    mutating func normalize() {
        var seen: Set<UUID> = []
        var cleaned: [BrowserProfile] = []
        for profile in profiles where seen.insert(profile.id).inserted {
            cleaned.append(profile)
        }
        if let index = cleaned.firstIndex(where: \.isDefault) {
            let existing = cleaned.remove(at: index)
            cleaned.insert(existing, at: 0)
        } else {
            cleaned.insert(.defaultProfile, at: 0)
        }
        profiles = cleaned
        projectDefaults = projectDefaults.filter { seen.contains($0.value) || $0.value == BrowserProfile.defaultID }
        trust.trusted = Self.unique(trust.trusted)
        trust.blocked = Self.unique(trust.blocked)
        contentBlocking.normalize()
    }

    private static func unique(_ entries: [String]) -> [String] {
        var seen: Set<String> = []
        return entries.filter { seen.insert($0).inserted }
    }
}

// MARK: - Store

/// The app-wide, observable browser settings, saved to `UserDefaults` on
/// every change.
@MainActor
final class BrowserSettingsStore: ObservableObject {
    static let defaultsKey = "PCodeBrowserSettings"
    static let shared = BrowserSettingsStore(profileStore: .shared, approvalDirectory:
        BrowserExtensions.defaultDirectory.deletingLastPathComponent().appendingPathComponent("browser-page-approval"))

    /// Named data stores (`WKWebsiteDataStore(forIdentifier:)`) need macOS 14.
    /// On older macOS only Default exists: `addProfile` does nothing and
    /// `dataStore(for:)` returns `.default()` for every profile (so a profile
    /// synced from a newer Mac shares Default's cookies there).
    static var canCreateProfiles: Bool {
        if #available(macOS 14.0, *) { return true }
        return false
    }

    var canCreateProfiles: Bool { Self.canCreateProfiles }

    @Published private(set) var settings: BrowserSettings

    var profiles: [BrowserProfile] {
        if let profileStore {
            return profileStore.profiles.map(\.asBrowserProfile)
        }
        return settings.profiles
    }
    var trust: BrowserTrust { settings.trust }
    var searchEngine: BrowserSearchEngine { settings.searchEngine }
    var openLinksIn: BrowserLinkTarget { settings.openLinksIn }
    var routeTerminalOpen: Bool { settings.routeTerminalOpen }
    var sessionLinks: SessionLinkMode { settings.sessionLinks }
    /// Whether a link clicked in a session opens in Pcode Browser. Also true when
    /// Pcode is the macOS default browser: handing the link to the system would
    /// bring it straight back without the session's profile.
    var opensWebLinksInPcode: Bool { openLinksIn == .pcode || SystemURLHandler.isDefaultBrowser }
    /// True when terminal CLI routing (`$BROWSER` + `open` shim) is active.
    var isTerminalOpenRoutingEnabled: Bool { settings.openLinksIn == .pcode && settings.routeTerminalOpen }
    var autoArchive: BrowserAutoArchive { settings.autoArchive }
    var autoUnload: BrowserAutoUnload { settings.autoUnload }
    var autoSaveDownloads: Bool { settings.autoSaveDownloads }
    var saveAgentHistory: Bool { settings.saveAgentHistory }
    var contentBlocking: BrowserContentBlocking { settings.contentBlocking }

    private let defaults: UserDefaults
    private let profileStore: ProfileStore?
    private let profileDeleted: @MainActor (UUID) -> Void
    private var dataStores: [UUID: WKWebsiteDataStore] = [:]
    /// Owned by a separate settings instance, never the global profile registry.
    let bitwardenStore: WKWebsiteDataStore?
    let browserTabs = NSHashTable<BrowserTab>.weakObjects()
    var loginEpoch = UUID()
    @Published var loginBoundary: BrowserAuthHandoff?
    @Published private(set) var manualSignIn = false
    var loginPaused: Bool { manualSignIn || loginBoundary != nil }

    private var manualSources = Set<UUID>()
    func isManualSignInSource(_ source: UUID) -> Bool {
        manualSources.contains(source)
    }
    func setManualSignIn(_ active: Bool, source: UUID) {
        if active {
            manualSources.insert(source)
            loginBoundary?.pauseReview()
        } else {
            manualSources.remove(source)
        }
        loginEpoch = UUID()
        manualSignIn = !manualSources.isEmpty
        for tab in browserTabs.allObjects {
            if active { tab.revokeAgentAccess() }
            tab.objectWillChange.send()
        }
    }
    var protectsAgentLogin: Bool {
        !isBitwardenIsolated && defaults.string(forKey: "BitwardenProfileID").flatMap(UUID.init(uuidString:)) != nil
    }
    private let protectedSites: WKWebsiteDataStore?
    let approvalDirectory: URL?
    private var protectedProfiles: Set<UUID> = []
    let isReviewBrowser: Bool
    weak var reviewBoundary: BrowserAuthHandoff?

    /// A shared cookie jar never goes back to unrestricted automation, even
    /// after switching vaults, removing Bitwarden or resetting its preferences.
    func requiresPageApproval(_ id: UUID) -> Bool {
        guard let directory = approvalDirectory else { return false }
        if protectedProfiles.contains(id) { return true }
        do {
            _ = try directory.appendingPathComponent(id.uuidString).resourceValues(forKeys: [.isRegularFileKey])
            protectedProfiles.insert(id)
            return true
        } catch CocoaError.fileReadNoSuchFile { return false }
        catch CocoaError.fileNoSuchFile { return false }
        catch { return true }
    }

    func requirePageApproval(for tab: BrowserTab) -> Bool {
        let id = tab.historyProfileID
        guard let directory = approvalDirectory, tab.settings === self, !tab.isClosed,
              !isBitwardenIsolated, profile(id: id)?.allowAgent == true, tab.dataStore.isPersistent,
              tab.dataStore === dataStore(for: id),
              browserTabs.allObjects.filter({ $0.dataStore === tab.dataStore }).allSatisfy({
                  !$0.agentIsActing && !$0.agentActionLockHeld && !$0.isClosed && $0.pendingUpload == nil
              }) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(id.uuidString)
            let marker = Data("page-approval".utf8)
            try marker.write(to: url, options: .atomic)
            guard try Data(contentsOf: url) == marker else { return false }
        } catch { return false }
        protectedProfiles.insert(id)
        loginEpoch = UUID()
        for sibling in browserTabs.allObjects where sibling.dataStore === tab.dataStore { sibling.revokeAgentAccess() }
        objectWillChange.send()
        return true
    }
    lazy var downloadList: BrowserDownloadList = isBitwardenIsolated ? BrowserDownloadList(file: nil) : .shared
    var isBitwardenIsolated: Bool { bitwardenStore != nil }
    /// `BrowserExtensionHost` (macOS 15.4+) when extensions are opted in, else nil.
    /// Type-erased because a stored property can't carry newer availability.
    lazy var extensionHost: AnyObject? = BrowserExtensions.makeHost(defaults: defaults)
    lazy var extensionPins = BrowserExtensionPins(defaults: defaults)

    /// Settings > Browser > Extensions. Falls back to the spike's hidden default until set.
    var extensionsEnabled: Bool { BrowserExtensions.isEnabled(defaults: defaults) }

    /// Tabs opened from now on get extensions (or none); turning them off also unloads them
    /// from tabs already open.
    func setExtensionsEnabled(_ enabled: Bool) {
        objectWillChange.send()
        defaults.set(enabled, forKey: BrowserExtensions.enabledKey)
        guard #available(macOS 15.4, *) else { return }
        if let host = extensionHost as? BrowserExtensionHost {
            enabled ? host.activate() : host.deactivate()
        } else if enabled {
            extensionHost = BrowserExtensions.makeHost(defaults: defaults)
        }
    }
    /// Remembered camera/microphone grants ("Always Allow"), by profile and origin.
    lazy var mediaPermissions = BrowserMediaPermissionStore(defaults: defaults)
    private var cancellables: Set<AnyCancellable> = []

    /// - Parameter profileStore: When provided (as in `.shared`), profiles and
    ///   per-project defaults come from the unified `ProfileStore` so
    ///   folder rules, AI logins, and browser profiles stay in sync.
    /// - Parameter profileDeleted: Runs after a profile is removed from the
    ///   settings. The default removes its website data store and history;
    ///   tests pass a recorder.
    init(
        defaults: UserDefaults = .standard,
        profileStore: ProfileStore? = nil,
        isolatedBitwarden: Bool = false,
        bitwardenProfile: UUID? = nil,
        protectedSites: WKWebsiteDataStore? = nil,
        sharedVault: WKWebsiteDataStore? = nil,
        approvalDirectory: URL? = nil,
        reviewStore: WKWebsiteDataStore? = nil,
        profileDeleted: (@MainActor (UUID) -> Void)? = nil
    ) {
        self.defaults = defaults
        precondition(protectedSites == nil || (isolatedBitwarden && bitwardenProfile != nil))
        self.approvalDirectory = approvalDirectory
        isReviewBrowser = reviewStore != nil
        self.protectedSites = protectedSites
        if let reviewStore {
            precondition(isolatedBitwarden && bitwardenProfile == nil && protectedSites == nil)
            self.bitwardenStore = reviewStore
        } else if #available(macOS 15.4, *), let bitwardenProfile {
            precondition(isolatedBitwarden && bitwardenProfile != BrowserProfile.defaultID)
            precondition(sharedVault == nil || sharedVault?.identifier == bitwardenProfile)
            self.bitwardenStore = sharedVault ?? WKWebsiteDataStore(forIdentifier: bitwardenProfile)
        } else {
            self.bitwardenStore = isolatedBitwarden ? .nonPersistent() : nil
        }
        self.profileStore = profileStore
        self.profileDeleted = profileDeleted ?? { BrowserSettingsStore.removeProfileData($0) }
        settings = Self.load(from: defaults)
        if isolatedBitwarden {
            precondition(profileStore == nil && defaults !== UserDefaults.standard)
            settings = BrowserSettings()
            settings.profiles[0].allowAgent = false
            settings.profiles[0].name = bitwardenProfile == nil ? "Bitwarden Trial" : "Bitwarden"
            if isReviewBrowser { extensionHost = nil }
            settings.loginChoice = .manual
            settings.autoSaveDownloads = false
        }
        if let profileStore {
            profileStore.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            NotificationCenter.default
                .publisher(for: ProfileStore.profileWillBeDeletedNotification, object: profileStore)
                .sink { [weak self] notification in
                    guard let self, let id = notification.userInfo?["profileID"] as? UUID else { return }
                    NotificationCenter.default.post(
                        name: Self.profileWillBeDeletedNotification,
                        object: self,
                        userInfo: ["profileID": id]
                    )
                    self.forgetProfile(id)
                    self.profileDeleted(id)
                }
                .store(in: &cancellables)
        }
    }

    /// Where undecodable settings are copied before defaults replace them.
    static let backupKey = "PCodeBrowserSettings.unreadable"

    static func load(from defaults: UserDefaults) -> BrowserSettings {
        guard let data = defaults.data(forKey: defaultsKey) else { return BrowserSettings() }
        do {
            return try JSONDecoder().decode(BrowserSettings.self, from: data)
        } catch {
            NSLog("PCodeBrowserSettings: unreadable, kept under %@: %@", backupKey, "\(error)")
            defaults.set(data, forKey: backupKey)
            return BrowserSettings()
        }
    }

    private func update(_ change: (inout BrowserSettings) -> Void) {
        var next = settings
        change(&next)
        next.normalize()
        guard next != settings else { return }
        settings = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    func profile(id: UUID) -> BrowserProfile? {
        if let profileStore {
            return profileStore.profile(id: id)?.asBrowserProfile
        }
        return settings.profile(id: id)
    }

    // MARK: Profiles

    /// Adds a profile, or returns nil on macOS < 14. A blank name becomes "Profile N".
    @discardableResult
    func addProfile(name: String) -> BrowserProfile? {
        guard canCreateProfiles else { return nil }
        if let profileStore {
            return profileStore.addProfile(name: name).asBrowserProfile
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = BrowserProfile(name: trimmed.isEmpty ? "Profile \(settings.profiles.count + 1)" : trimmed)
        update { $0.profiles.append(profile) }
        return profile
    }

    /// Renames a profile, Default included. A blank name is ignored.
    func renameProfile(_ id: UUID, to name: String) {
        if let profileStore {
            profileStore.renameProfile(id, to: name)
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update { settings in
            guard let index = settings.profiles.firstIndex(where: { $0.id == id }) else { return }
            settings.profiles[index].name = trimmed
        }
    }

    /// Posted (main thread, `object` = the store, `userInfo["profileID"]` =
    /// the UUID) just before a profile's data is removed. Browser panes close
    /// that profile's tabs on it: WebKit refuses to remove a data store a
    /// live web view still uses.
    static let profileWillBeDeletedNotification = Notification.Name("PCodeBrowserProfileWillBeDeleted")

    /// Deletes a profile (never Default), clears project defaults that
    /// pointed at it, and removes its website data and history, after
    /// posting `profileWillBeDeletedNotification`.
    func deleteProfile(_ id: UUID) {
        if let profileStore {
            profileStore.deleteProfile(id)
            return
        }
        guard id != BrowserProfile.defaultID, settings.profile(id: id) != nil else { return }
        NotificationCenter.default.post(
            name: Self.profileWillBeDeletedNotification, object: self, userInfo: ["profileID": id])
        update { settings in
            settings.profiles.removeAll { $0.id == id }
            settings.projectDefaults = settings.projectDefaults.filter { $0.value != id }
        }
        forgetProfile(id)
        profileDeleted(id)
    }

    /// Drops what this store holds for a deleted profile, so its website data store is no
    /// longer in use when `profileDeleted` removes it.
    private func forgetProfile(_ id: UUID) {
        dataStores[id] = nil
        mediaPermissions.forgetProfile(id)
        if #available(macOS 15.4, *), let host = extensionHost as? BrowserExtensionHost {
            host.removeController(for: id)
            host.removeInstalled(profileID: id)
        } else {
            BrowserExtensionDecisions(defaults: defaults).forgetProfile(id)
            BrowserExtensions.removeInstalled(in: BrowserExtensions.defaultDirectory, profileID: id)
        }
    }

    func isHumanOnly(_ id: UUID) -> Bool {
        if let profileStore { return profileStore.isHumanOnly(id) }
        return profile(id: id)?.allowAgent == false
    }

    /// Observe the incoming value, not objectWillChange's stale snapshot. Close
    /// the protected browser before control can be granted to an agent again.
    func observeAgentAccess(_ id: UUID, expected: Bool = false, revoke: @escaping () -> Void) -> AnyCancellable {
        if let profileStore {
            return profileStore.$config.sink { config in
                if config.profile(id: id)?.allowAgent != expected { revoke() }
            }
        }
        return $settings.sink { settings in
            if settings.profile(id: id)?.allowAgent != expected { revoke() }
        }
    }

    func setAllowAgent(_ allow: Bool, forProfile id: UUID) {
        if let profileStore {
            profileStore.setAllowAgent(allow, forProfile: id)
            return
        }
        update { settings in
            guard let index = settings.profiles.firstIndex(where: { $0.id == id }) else { return }
            settings.profiles[index].allowAgent = allow
        }
    }

    func defaultProfile(forProject projectPath: String?) -> BrowserProfile {
        if let profileStore {
            return profileStore.profile(forProject: projectPath).asBrowserProfile
        }
        return settings.defaultProfile(forProject: projectPath)
    }

    /// A link with a known project (including a closed session in Peek) uses
    /// that project's identity. Only unscoped links inherit the Space's profile.
    func profileForLink(projectPath: String?, spaceProfileID: UUID?) -> BrowserProfile {
        if projectPath == nil, let spaceProfileID, let preferred = profile(id: spaceProfileID) {
            return preferred
        }
        return defaultProfile(forProject: projectPath)
    }

    /// Sets the profile new tabs in `projectPath` use; nil or Default clears it.
    func setDefaultProfile(_ id: UUID?, forProject projectPath: String) {
        if let profileStore {
            profileStore.setProjectOverride(id, forProject: projectPath)
            return
        }
        update { settings in
            if let id, id != BrowserProfile.defaultID, settings.profile(id: id) != nil {
                settings.projectDefaults[projectPath] = id
            } else {
                settings.projectDefaults[projectPath] = nil
            }
        }
    }

    /// The website data store for a profile's web views (cached, so tabs in
    /// one profile share one object). Default, unknown profiles and every
    /// profile on macOS < 14 get `.default()`.
    func dataStore(for profileID: UUID) -> WKWebsiteDataStore {
        if let bitwardenStore { return protectedSites ?? bitwardenStore }
        guard profileID != BrowserProfile.defaultID, profile(id: profileID) != nil else {
            return .default()
        }
        if let cached = dataStores[profileID] { return cached }
        if #available(macOS 14.0, *) {
            let store = WKWebsiteDataStore(forIdentifier: profileID)
            dataStores[profileID] = store
            return store
        }
        return .default()
    }

    static func removeProfileData(_ id: UUID) {
        BrowserHistory.shared.clearAllHistory(profileID: id)
        if #available(macOS 14.0, *) {
            WKWebsiteDataStore.remove(forIdentifier: id) { error in
                if let error {
                    NSLog("PCodeBrowserSettings: removing data store %@ failed: %@", id.uuidString, "\(error)")
                }
            }
        }
    }

    // MARK: Trusted sites

    func setTrustMode(_ mode: BrowserTrust.Mode) {
        update { $0.trust.mode = mode }
    }

    /// Adds `entry` (normalized) to the trusted list and drops it from
    /// blocked. Returns false if it has no usable host.
    @discardableResult
    func addTrusted(_ entry: String) -> Bool {
        guard let host = BrowserTrust.normalizedEntry(entry) else { return false }
        update { settings in
            settings.trust.blocked.removeAll { BrowserTrust.normalizedEntry($0) == host }
            if !settings.trust.trusted.contains(host) { settings.trust.trusted.append(host) }
        }
        return true
    }

    /// The prompt's Always Allow: trust exactly `host` (and its subdomains)
    /// from now on, `www.` kept, and drop any blocked entry that covers it so
    /// the choice sticks. Returns false if `host` isn't usable.
    @discardableResult
    func alwaysTrust(host: String) -> Bool {
        guard let entry = BrowserTrust.exactEntry(forHost: host) else { return false }
        update { settings in
            settings.trust.blocked.removeAll { BrowserTrust.host(entry, matches: $0) }
            if !settings.trust.trusted.contains(entry) { settings.trust.trusted.append(entry) }
        }
        return true
    }

    func removeTrusted(_ entry: String) {
        update { $0.trust.trusted.removeAll { $0 == entry } }
    }

    /// Adds `entry` (normalized) to the blocked list and drops it from
    /// trusted. Returns false if it has no usable host.
    @discardableResult
    func addBlocked(_ entry: String) -> Bool {
        guard let host = BrowserTrust.normalizedEntry(entry) else { return false }
        update { settings in
            settings.trust.trusted.removeAll { BrowserTrust.normalizedEntry($0) == host }
            if !settings.trust.blocked.contains(host) { settings.trust.blocked.append(host) }
        }
        return true
    }

    func removeBlocked(_ entry: String) {
        update { $0.trust.blocked.removeAll { $0 == entry } }
    }

    // MARK: Links

    func setCLIFillEnabled(_ enabled: Bool) {
        update { $0.cliFillEnabled = enabled }
    }

    func setLoginChoice(_ choice: BrowserLoginChoice) {
        update { $0.loginChoice = choice }
    }

    func setAddressPlacement(_ placement: BrowserAddressPlacement) {
        update { $0.addressPlacement = placement }
    }

    func setOpenLinksIn(_ target: BrowserLinkTarget) {
        update { $0.openLinksIn = target }
    }

    func setSessionLinks(_ mode: SessionLinkMode) {
        update { $0.sessionLinks = mode }
    }

    func setRouteTerminalOpen(_ enabled: Bool) {
        update { $0.routeTerminalOpen = enabled }
    }

    // MARK: Archive

    func setAutoArchive(_ value: BrowserAutoArchive) {
        update { $0.autoArchive = value }
    }

    func setAutoUnload(_ value: BrowserAutoUnload) {
        update { $0.autoUnload = value }
    }

    // MARK: History

    func setSaveAgentHistory(_ value: Bool) {
        update { $0.saveAgentHistory = value }
    }

    // MARK: Downloads

    func setAutoSaveDownloads(_ value: Bool) {
        update { $0.autoSaveDownloads = value }
    }

    // MARK: Content Blocking

    func setFilterList(_ list: BrowserFilterList, enabled: Bool) {
        update { settings in
            var ids = Set(settings.contentBlocking.enabledFilterLists)
            if enabled { ids.insert(list.rawValue) } else { ids.remove(list.rawValue) }
            settings.contentBlocking.enabledFilterLists = BrowserFilterList.allCases
                .map(\.rawValue).filter(ids.contains)
        }
    }

    func setCustomContentRules(_ rules: String) {
        update { $0.contentBlocking.customRules = rules }
    }

    func setContentBlockingEnabled(_ enabled: Bool) {
        update { $0.contentBlocking.enabled = enabled }
    }

    /// Adds `entry` (normalized) to the content-blocking allowlist. Returns false if unusable or loopback.
    @discardableResult
    func addContentBlockingAllowlist(_ entry: String) -> Bool {
        guard let host = BrowserContentBlocking.normalizedSiteHost(entry) else { return false }
        update { settings in
            if !settings.contentBlocking.allowlistedHosts.contains(host) {
                settings.contentBlocking.allowlistedHosts.append(host)
            }
        }
        return true
    }

    func removeContentBlockingAllowlist(_ entry: String) {
        update { $0.contentBlocking.allowlistedHosts.removeAll { $0 == entry } }
    }

    /// Disables or re-enables content blocking for the site at `url`. Disabling adds its normalized
    /// host to the allowlist; re-enabling removes every allowlist entry covering that host.
    @discardableResult
    func setContentBlockingDisabled(_ disabled: Bool, forSite url: URL?) -> Bool {
        guard let host = BrowserContentBlocking.siteHost(for: url) else { return false }
        if disabled {
            return addContentBlockingAllowlist(host)
        }
        let rawHost = url.map { BrowserTrust.trustURL(for: $0).host } ?? nil
        update { settings in
            settings.contentBlocking.allowlistedHosts.removeAll { entry in
                BrowserContentBlocking.host(host, matches: entry)
                    || (rawHost.map { BrowserContentBlocking.host($0, matches: entry) } ?? false)
            }
        }
        return true
    }

    // MARK: Adaptive Dark Mode

    func setAdaptiveDarkMode(_ enabled: Bool) {
        update {
            $0.adaptiveDarkMode.enabled = enabled
            $0.adaptiveDarkMode.introduced = true
        }
    }

    func dismissAdaptiveDarkModeOffer() {
        update { $0.adaptiveDarkMode.introduced = true }
    }

    func setAdaptiveDarkModeExcluded(_ excluded: Bool, host: String) {
        update { $0.adaptiveDarkMode.setExcluded(excluded, host: host) }
    }

    // MARK: Search

    func setSearchEngine(_ engine: BrowserSearchEngine) {
        update { $0.searchEngine = engine }
    }

    /// `BrowserAddressBar.destination` with the current search engine.
    func destination(for input: String) -> URL? {
        BrowserAddressBar.destination(for: input, engine: settings.searchEngine)
    }
}
