import Foundation

/// Per-tab metadata only. The page can forge any bridge message: never copy arbitrary
/// strings (even method names, validation messages or error descriptions) into this log.
///
/// The one exception is a local dev page (`localDev`, decided natively from the posting
/// frame's security origin and the web view's URL, never from the message) requesting a
/// loopback URL: there the agent is debugging the user's own server, so the full path,
/// redacted query and headers, and a capped body excerpt are recorded (`LocalDetails`).
struct PCodeBrowserDiagnostics {
    private struct Event {
        let text: String
        let failed: Bool
        let hint: String?
        /// Indented extra lines shown only by `read("network")`; dropped first under the budget.
        var details: String?
        /// Structured form of a local dev request for the drawer's Network tab (details live
        /// in `details` so the budget governs both views).
        var entry: PCodeBrowserNetworkEntry? = nil
    }

    private static let limit = 100
    /// Total bytes of `details` kept across the network buffer; oldest details go first.
    static let detailsBudget = 32_768
    private var network: [Event] = [] {
        didSet { networkRevision &+= 1 }
    }
    /// Changes whenever the request log does, so observers can skip rebuilding `localRequests`
    /// on console, action and timeline-only mutations.
    private(set) var networkRevision = 0
    private var timeline: [Event] = []
    private var sequence = 0
    private var actions: [(date: Date, label: String)] = []

    mutating func action(_ name: String) {
        switch name {
        case "navigate", "history", "click", "type", "scroll", "press", "select", "check", "hover",
             "drag", "scroll_to", "fill_form", "click_at", "upload":
            let now = Date()
            let label = "#\(sequence + 1) \(name)"
            record("action \(name)", date: now)
            actions.append((now, label))
            if actions.count > Self.limit { actions.removeFirst() }
        default: break
        }
    }

    mutating func redirect() {
        record("navigation redirected", elapsed: 0)
    }

    mutating func navigation(byAgent: Bool) {
        if !byAgent { actions.removeAll() }
        record(byAgent ? "navigation committed (agent)" : "navigation committed (user)", elapsed: 0)
    }

    mutating func console(_ level: String) {
        if level == "warn" || level == "error" {
            record("console \(level)", failed: level == "error", elapsed: 0)
        }
    }

    /// Returns a sanitized summary for the existing console on failed requests only.
    /// `localDev` must come from trusted native state (see the type comment); the returned
    /// console summary stays the strict route shape either way.
    mutating func receive(_ data: [String: Any], localDev: Bool = false) -> String? {
        switch data["kind"] as? String {
        case "validation":
            guard let reason = data["reason"] as? String,
                  ["valueMissing", "typeMismatch", "patternMismatch", "tooLong", "tooShort", "rangeUnderflow",
                   "rangeOverflow", "stepMismatch", "badInput", "customError"].contains(reason) else { return nil }
            record("form invalid", failed: true, hint: reason, elapsed: 0)
        case "fetch", "xhr":
            guard let kind = data["kind"] as? String, let method = data["method"] as? String,
                  ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "OTHER"].contains(method),
                  let status = data["status"] as? Int, status == 0 || (100...599).contains(status),
                  let elapsed = data["ms"] as? Int, (0...3_600_000).contains(elapsed) else { return nil }
            let opaque = kind == "fetch" && status == 0 && data["opaque"] as? Bool == true
            let aborted = status == 0 && !opaque && data["aborted"] as? Bool == true
            let outcome = opaque ? "opaque" : (aborted ? "aborted" : String(status))
            let head = "\(kind) \(method) \(outcome) \(elapsed)ms"
            var summary = head
            if let route = data["route"] as? String, !route.isEmpty, route.utf8.count <= 80 {
                let safe: Set<Substring> = ["api", "v1", "v2", "v3", "graphql", "auth", "login", "users",
                                            "settings", "profile", "search", "upload", "download", "*"]
                let parts = route.split(separator: "/", omittingEmptySubsequences: false)
                if parts.count <= 8, parts.allSatisfy(safe.contains) { summary += " /" + route }
            }
            let local = localDev ? LocalDetails(data, status: status) : nil
            var text = local.map { head + " " + $0.path } ?? summary
            if data["redirected"] as? Bool == true {
                summary += " (redirected)"
                text += " (redirected)"
            }
            let hint = Self.failureHint(status: status, opaque: opaque, aborted: aborted)
            let entry = local.map {
                PCodeBrowserNetworkEntry(
                    id: sequence + 1, date: Date(), kind: kind, method: method, outcome: outcome,
                    elapsedMs: elapsed, path: $0.path, redirected: data["redirected"] as? Bool == true,
                    failed: hint != nil, hint: hint, details: nil
                )
            }
            record(text, date: entry?.date ?? Date(), failed: hint != nil, hint: hint, elapsed: elapsed,
                   request: true, details: local?.lines, entry: entry)
            if hint != nil { return summary }
        default: break
        }
        return nil
    }

    private mutating func record(
        _ text: String, date: Date = Date(), failed: Bool = false, hint: String? = nil,
        elapsed: Int? = nil, request: Bool = false, details: String? = nil,
        entry: PCodeBrowserNetworkEntry? = nil
    ) {
        sequence += 1
        var line = "#\(sequence) \(Int(date.timeIntervalSince1970 * 1000)) \(text)"
        // Correlation by estimated start time, not causation. A slow request may
        // finish after another click, and background polling can coincide with either.
        if let elapsed {
            let start = date.addingTimeInterval(-Double(elapsed) / 1000)
            if let action = actions.last(where: { $0.date <= start && start.timeIntervalSince($0.date) <= 5 }) {
                line += " (after \(action.label))"
            }
        }
        let event = Event(text: line, failed: failed, hint: hint, details: nil)
        timeline.append(event)
        if timeline.count > Self.limit { timeline.removeFirst() }
        if request {
            network.append(Event(text: line, failed: failed, hint: hint, details: details, entry: entry))
            if network.count > Self.limit { network.removeFirst() }
            if details != nil { enforceDetailsBudget() }
        }
    }

    private mutating func enforceDetailsBudget() {
        var total = network.reduce(0) { $0 + ($1.details?.utf8.count ?? 0) }
        var index = 0
        while total > Self.detailsBudget, index < network.count {
            total -= network[index].details?.utf8.count ?? 0
            network[index].details = nil
            index += 1
        }
    }

    mutating func clear() {
        network.removeAll()
        timeline.removeAll()
        actions.removeAll()
    }

    /// Empties the request log (the agent's `network` view and the drawer's Network tab).
    mutating func clearNetwork() {
        network.removeAll()
    }

    /// Local dev requests in the network buffer, oldest first, with whatever redacted details
    /// the budget has kept. Same data the agent reads; nothing beyond it.
    var localRequests: [PCodeBrowserNetworkEntry] {
        network.compactMap { event in
            guard var entry = event.entry else { return nil }
            entry.details = event.details
            return entry
        }
    }

    mutating func read(_ action: String, params: [String: Any]) -> [String: Any] {
        let requests = action == "network"
        let events = requests ? network : timeline
        if params["clear"] as? Bool == true {
            if requests { network.removeAll() } else { timeline.removeAll(); actions.removeAll() }
        }
        let preview = params["preview"] as? Bool == true
        let failedOnly = params["failed_only"] as? Bool == true
        let lines = events.filter { !failedOnly || $0.failed }.map { event in
            var line = event.text
            if preview, let hint = event.hint { line += " — " + hint }
            if let details = event.details { line += "\n" + details }
            return line
        }
        let title = requests ? "Network (main-frame fetch/XHR)" : "Activity timeline"
        let header = "\(title): \(lines.count) events (Unix ms; action links are approximate)"
        return ["ok": true, "message": ([header] + lines).joined(separator: "\n")]
    }

    private static func failureHint(status: Int, opaque: Bool, aborted: Bool) -> String? {
        switch status {
        case 0: return (opaque || aborted) ? nil : "request failed"
        case 400, 422: return "check request validation"
        case 401, 403: return "check authentication or permissions"
        case 429: return "rate limited"
        case 400...499: return "client error"
        case 500...599: return "server error"
        default: return nil
        }
    }

    /// Human-facing summary for the local Console drawer using a scrubbed `origin + path` URL
    /// (no userinfo, query, or fragment). Never stored in `network`/`timeline` or returned to agents.
    static func consoleDisplaySummary(for data: [String: Any]) -> String? {
        guard let kind = data["kind"] as? String, kind == "fetch" || kind == "xhr",
              let method = data["method"] as? String,
              ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "OTHER"].contains(method),
              let status = data["status"] as? Int, status == 0 || (100...599).contains(status),
              let elapsed = data["ms"] as? Int, (0...3_600_000).contains(elapsed) else { return nil }
        let opaque = kind == "fetch" && status == 0 && data["opaque"] as? Bool == true
        let aborted = status == 0 && !opaque && data["aborted"] as? Bool == true
        guard failureHint(status: status, opaque: opaque, aborted: aborted) != nil,
              let rawURL = data["url"] as? String,
              let displayURL = scrubbedDisplayURL(rawURL) else { return nil }
        var summary = "\(kind) \(method) \(status) \(elapsed)ms \(displayURL)"
        if data["redirected"] as? Bool == true { summary += " (redirected)" }
        return summary
    }

    /// Extra request detail for a loopback request from a local dev page. Built only when the
    /// caller has already established `localDev` natively; this still re-checks that the claimed
    /// target is loopback and redacts secrets, since the page can put anything in the message.
    struct LocalDetails {
        static let maxPathBytes = 512
        static let maxBodyBytes = 2_048
        /// What the page script sends and Swift scrubs before cutting to `maxBodyBytes`.
        static let maxBodyInputCharacters = 8_192
        static let maxHeaders = 30
        static let maxHeaderValueBytes = 256
        static let redacted = "[redacted]"

        /// Path plus redacted query, e.g. `/api/items?id=3&token=[redacted]`.
        let path: String
        /// Indented lines for the network view, or nil when there is nothing beyond the path.
        let lines: String?

        init?(_ data: [String: Any], status: Int) {
            guard let raw = data["full"] as? String, !raw.isEmpty, raw.utf8.count <= 8_192,
                  !raw.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
                  let comps = URLComponents(string: raw),
                  let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  PCodeBrowserFixBrief.isLocalDevPage(comps.url) else { return nil }
            var path = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
            if let query = comps.percentEncodedQuery, !query.isEmpty {
                path += "?" + Self.redactedQuery(query)
            }
            self.path = Self.truncated(path, bytes: Self.maxPathBytes)

            var out: [String] = []
            for (key, label) in [("reqHeaders", "request headers"), ("resHeaders", "response headers")] {
                let headers = Self.headers(data[key])
                if !headers.isEmpty { out.append("  \(label):\n" + headers.map { "    " + $0 }.joined(separator: "\n")) }
            }
            let type = Self.mediaType(data["contentType"])
            if let body = data["body"] as? String,
               let excerpt = Self.bodyExcerpt(body, type: type, status: status) {
                var label = "  response body"
                let notes = [type, (data["bodyTruncated"] as? Bool == true || excerpt.cut) ? "truncated" : nil]
                    .compactMap { $0 }
                if !notes.isEmpty { label += " (" + notes.joined(separator: ", ") + ")" }
                out.append(label + ":\n    " + excerpt.text)
            }
            lines = out.isEmpty ? nil : out.joined(separator: "\n")
        }

        /// `bodyKey`: a bare `code` (`{"code": "NOT_FOUND"}`) is an error code in a response
        /// body, not a secret; `authCode` and friends still count.
        static func isSensitiveName(_ raw: String, bodyKey: Bool = false) -> Bool {
            let name = (raw.removingPercentEncoding ?? raw)
            let lower = name.lowercased()
            for needle in ["token", "secret", "password", "passwd", "apikey", "api_key", "api-key",
                           "cookie", "credential", "authorization", "session", "signature"]
                where lower.contains(needle) { return true }
            // Word-level checks for short words that would over-match as substrings.
            let split = name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1_$2", options: .regularExpression)
            let words = split.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            let sensitive: Set<Substring> = ["key", "auth", "code", "sig", "sid", "pwd", "pass", "otp", "totp",
                                             "jwt", "pin", "nonce", "bearer", "csrf", "xsrf"]
            if bodyKey, words == ["code"] { return false }
            return words.contains(where: sensitive.contains)
        }

        private static let jsonPairRegex = try! NSRegularExpression(
            pattern: #""((?:[^"\\\n]|\\.){1,64})"(\s*:\s*)("(?:[^"\\]|\\.)*(?:"|$)|-?[0-9][0-9.eE+-]*)"#
        )

        /// Redacts JSON string/number values whose key looks secret (`accessToken`, `csrfToken`,
        /// `privateKey`, ...), including a value cut off at the end of the excerpt.
        static func redactedJSONValues(_ text: String) -> String {
            let ns = text as NSString
            var out = text
            for match in jsonPairRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                let key = ns.substring(with: match.range(at: 1))
                guard isSensitiveName(key, bodyKey: true),
                      let range = Range(match.range(at: 3), in: out) else { continue }
                out.replaceSubrange(range, with: "\"\(redacted)\"")
            }
            return out
        }

        /// Drops control, line/paragraph separator and bidi override characters (keeping `\n` and
        /// tab only when `newlines`), so nothing can start an unindented line or reorder text.
        static func printable(_ text: String, newlines: Bool) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
                if newlines, scalar == "\n" || scalar == "\t" { return true }
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator: return false
                default: break
                }
                switch scalar.value {
                case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return false
                default: return true
                }
            }))
        }

        static func redactedQuery(_ query: String) -> String {
            query.split(separator: "&", omittingEmptySubsequences: false).map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, isSensitiveName(String(parts[0])) else { return String(pair) }
                return String(parts[0]) + "=" + redacted
            }.joined(separator: "&")
        }

        private static func headers(_ value: Any?) -> [String] {
            guard let pairs = value as? [[Any]] else { return [] }
            return pairs.prefix(maxHeaders).compactMap { pair in
                guard pair.count == 2, let name = pair[0] as? String, let raw = pair[1] as? String,
                      name.range(of: "^[!#$%&'*+.^_`|~0-9A-Za-z-]{1,64}$", options: .regularExpression) != nil
                else { return nil }
                let lower = name.lowercased()
                if isSensitiveName(lower) || lower == "proxy-authorization" || lower == "x-api-key" {
                    return "\(lower): \(redacted)"
                }
                let value = PCodeInspectorBrowserStore.sanitizeAgentText(printable(raw, newlines: false))
                return "\(lower): " + truncated(value, bytes: maxHeaderValueBytes)
            }
        }

        private static func mediaType(_ value: Any?) -> String? {
            guard let raw = value as? String, raw.utf8.count <= 256 else { return nil }
            let type = raw.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            return type.range(of: "^[a-z0-9.+-]+/[a-z0-9.+-]+$", options: .regularExpression) != nil ? type : nil
        }

        static func isTextual(_ type: String) -> Bool {
            type.hasPrefix("text/") && type != "text/event-stream"
                || ["json", "xml", "javascript", "graphql", "x-www-form-urlencoded"].contains(where: type.contains)
        }

        static func isBinary(_ type: String) -> Bool {
            ["image/", "audio/", "video/", "font/"].contains(where: type.hasPrefix)
                || ["octet-stream", "pdf", "zip", "gzip", "protobuf", "wasm", "msgpack", "event-stream"]
                    .contains(where: type.contains)
        }

        /// Failed requests and JSON/text responses only; never binary.
        private static func bodyExcerpt(_ body: String, type: String?, status: Int) -> (text: String, cut: Bool)? {
            guard !body.isEmpty else { return nil }
            if let type {
                guard !isBinary(type), status >= 400 || isTextual(type) else { return nil }
            } else if status < 400 {
                return nil
            }
            let sample = body.unicodeScalars.prefix(maxBodyBytes)
            let control = sample.filter { $0.value < 0x20 && !["\n", "\r", "\t"].contains($0) }.count
            let invalid = sample.filter { $0 == "\u{FFFD}" }.count
            guard !sample.contains("\0"), control * 10 <= sample.count, invalid * 100 <= sample.count else { return nil }
            // Scrub the whole received excerpt (several times the cap) before cutting, so a
            // secret straddling the cut is redacted rather than half shown.
            let input = String(body.prefix(maxBodyInputCharacters))
            let scrubbed = redactedJSONValues(PCodeInspectorBrowserStore.sanitizeAgentText(input))
                .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let clean = printable(scrubbed, newlines: true)
            // Every body line is indented, so a forged `#N ...` line can't pose as an event.
            let text = truncated(clean, bytes: maxBodyBytes).replacingOccurrences(of: "\n", with: "\n    ")
            return (text, clean.utf8.count > maxBodyBytes || input.count < body.count)
        }

        static func truncated(_ text: String, bytes: Int) -> String {
            guard text.utf8.count > bytes else { return text }
            var out = ""
            var used = 0
            for char in text {
                let size = char.utf8.count
                if used + size > bytes - 3 { break }
                out.append(char)
                used += size
            }
            return out + "…"
        }
    }

    static func scrubbedDisplayURL(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 2_048,
              !raw.unicodeScalars.contains(where: {
                  $0.value < 0x20 || $0.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains($0)
              }),
              var comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else { return nil }
        comps.scheme = scheme
        comps.user = nil
        comps.password = nil
        comps.query = nil
        comps.fragment = nil
        guard let clean = comps.string, !clean.isEmpty else { return nil }
        return clean
    }
}

/// One local dev fetch/XHR request as the browser drawer's Network tab shows it. Built only
/// from what `PCodeBrowserDiagnostics` already recorded (redacted path/query, scrubbed details).
struct PCodeBrowserNetworkEntry: Identifiable, Equatable {
    /// The diagnostics event number (`#N` in the agent's view), unique per tab.
    let id: Int
    let date: Date
    /// `fetch` or `xhr`.
    let kind: String
    let method: String
    /// HTTP status, `opaque`, `aborted`, or `0` for a network failure.
    let outcome: String
    let elapsedMs: Int
    /// Path plus redacted query, e.g. `/api/items?id=3&token=[redacted]`.
    let path: String
    let redirected: Bool
    let failed: Bool
    let hint: String?
    /// Indented header/body lines from `LocalDetails`, nil when absent or dropped by the budget.
    var details: String?

    var statusLabel: String { outcome == "0" ? "failed" : outcome }

    var pathWithoutQuery: String {
        path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
    }

    /// Redacted `name=value` query pairs, in order.
    var queryItems: [String] {
        guard let index = path.firstIndex(of: "?") else { return [] }
        return path[path.index(after: index)...].split(separator: "&").map(String.init)
    }

    /// `details` with the two-space event indent removed, for the expanded row.
    var detailText: String? {
        details.map { text in
            text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("  ") ? String($0.dropFirst(2)) : String($0) }
                .joined(separator: "\n")
        }
    }

    /// One plain-text line (plus indented details) for Copy.
    var copyText: String {
        var line = "\(method) \(statusLabel) \(elapsedMs)ms \(kind) \(path)"
        if redirected { line += " (redirected)" }
        if let hint { line += " — " + hint }
        if let details { line += "\n" + details }
        return line
    }
}
