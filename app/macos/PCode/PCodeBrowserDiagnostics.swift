import Foundation

/// Per-tab metadata only. The page can forge any bridge message: never copy arbitrary
/// strings (even method names, validation messages or error descriptions) into this log.
struct PCodeBrowserDiagnostics {
    private struct Event {
        let text: String
        let failed: Bool
        let hint: String?
    }

    private static let limit = 100
    private var network: [Event] = []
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
    mutating func receive(_ data: [String: Any]) -> String? {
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
            var summary = "\(kind) \(method) \(outcome) \(elapsed)ms"
            if let route = data["route"] as? String, !route.isEmpty, route.utf8.count <= 80 {
                let safe: Set<Substring> = ["api", "v1", "v2", "v3", "graphql", "auth", "login", "users",
                                            "settings", "profile", "search", "upload", "download", "*"]
                let parts = route.split(separator: "/", omittingEmptySubsequences: false)
                if parts.count <= 8, parts.allSatisfy(safe.contains) { summary += " /" + route }
            }
            if data["redirected"] as? Bool == true { summary += " (redirected)" }
            let hint = Self.failureHint(status: status, opaque: opaque, aborted: aborted)
            record(summary, failed: hint != nil, hint: hint, elapsed: elapsed, request: true)
            if hint != nil { return summary }
        default: break
        }
        return nil
    }

    private mutating func record(
        _ text: String, date: Date = Date(), failed: Bool = false, hint: String? = nil,
        elapsed: Int? = nil, request: Bool = false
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
        let event = Event(text: line, failed: failed, hint: hint)
        timeline.append(event)
        if timeline.count > Self.limit { timeline.removeFirst() }
        if request {
            network.append(event)
            if network.count > Self.limit { network.removeFirst() }
        }
    }

    mutating func clear() {
        network.removeAll()
        timeline.removeAll()
        actions.removeAll()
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
            if preview, let hint = event.hint { return event.text + " — " + hint }
            return event.text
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
