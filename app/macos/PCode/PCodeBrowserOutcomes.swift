import Foundation

extension PCodeInspectorBrowserStore {
    static let observedActions: Set<String> = [
        "click", "type", "press", "select", "check", "hover", "drag", "fill_form", "click_at", "history", "upload",
    ]

    /// A probe never consumes the snapshot diff cursor or renumbers interactive targets.
    func probe(_ tab: PCodeBrowserTab, _ conditions: [String: Any] = [:]) async -> [String: Any] {
        await tab.evalBridge("window.__pcodeBrowser.probe(conditions)", arguments: ["conditions": conditions])
    }

    static func waitError(_ conditions: [String: Any]) -> String? {
        let keys: Set<String> = ["text", "gone", "url_contains", "ref", "state", "dialog", "download", "timeout_ms"]
        guard Set(conditions.keys).isSubset(of: keys) else { return "Unsupported wait condition." }
        let strings = ["text", "gone", "url_contains", "ref"]
        for key in strings where conditions[key] != nil {
            guard let value = conditions[key] as? String, !value.isEmpty else { return "Invalid wait condition: \(key)." }
        }
        // The page probe runs in the main frame only; a frame ref there would read as "hidden".
        if let ref = conditions["ref"] as? String, PCodeBrowserAgentReach.Ref(ref)?.frameID != nil {
            return "browser_wait_for only supports main-frame refs (@eN), not cross-origin frame refs (@fN:eM). Poll with browser_snapshot to check content inside a cross-origin frame."
        }
        if let state = conditions["state"], conditions["ref"] == nil || !["visible", "enabled", "hidden"].contains(state as? String ?? "") {
            return "Use a ref with state visible, enabled or hidden."
        }
        if strings.contains(where: { conditions[$0] != nil }) || conditions["dialog"] is Bool || conditions["download"] as? Bool == true {
            return nil
        }
        return "Specify a page or download condition to wait for."
    }

    /// Called inside the tab lock and navigation trust scope. Never repeat the triggering action.
    func observe(_ tab: PCodeBrowserTab, conditions: [String: Any], before: String?,
                 completed: Int, includeSnapshot: Bool, result: [String: Any]) async -> [String: Any] {
        let timeout = min(20_000, max(0, conditions["timeout_ms"] as? Int ?? 5000))
        let deadline = ContinuousClock.now + .milliseconds(timeout)
        let waits = !conditions.isEmpty
        var output = result
        var lines = [result["message"] as? String ?? ""]
        while true {
            guard !Task.isCancelled, !tab.isClosed, !tab.isPausedOrWaiting, agentBlockedError(for: tab) == nil else {
                return ["ok": false, "error": "Browser observation interrupted. Inspect the page before retrying."]
            }
            // A human navigation can commit during a long wait independently of the
            // action that started it. Recheck the committed page, not the provisional URL.
            if let blocked = await checkCurrentPageTrust(tab) {
                return ["ok": false, "blocked_host": blocked, "error": "Site access blocked."]
            }
            guard !tab.isPausedOrWaiting, !tab.isClosed, agentBlockedError(for: tab) == nil else {
                return ["ok": false, "error": "Browser observation interrupted."]
            }
            let sample = await probe(tab, conditions)
            guard !Task.isCancelled, !tab.isClosed, !tab.isAgentBlocked, agentBlockedError(for: tab) == nil else {
                return tab.isAgentBlocked
                    ? tab.agentBlockedResult(for: "observe")
                    : ["ok": false, "error": "Browser observation interrupted."]
            }
            var matched = sample["matched"] as? Bool == true
            if conditions["download"] as? Bool == true {
                let status = await tab.transferAction("downloads", params: [:])
                matched = matched && (status["completed"] as? Int ?? 0) > completed
            }
            if !waits || matched {
                if waits { lines.append("Wait condition met.") }
                if let before, let after = sample["summary"] as? String {
                    let old = Set(before.split(separator: "\n"))
                    let additions = after.split(separator: "\n").filter { !old.contains($0) }.prefix(8)
                    if before == after {
                        lines.append("No visible change observed yet.")
                    } else if additions.isEmpty {
                        lines.append("Page content changed.")
                    } else {
                        lines.append("Changed:\n" + String(additions.joined(separator: "\n").prefix(1500)))
                    }
                }
                if includeSnapshot {
                    let page = await tab.performAgentAction("snapshot", params: [:])
                    guard page["ok"] as? Bool == true else { return page }
                    if let elements = page["elements"] as? String { lines.append(String(elements.prefix(8000))) }
                }
                output["message"] = lines.filter { !$0.isEmpty }.joined(separator: "\n")
                return output
            }
            guard ContinuousClock.now < deadline else {
                let warning = before == nil ? "" : " Action already dispatched; inspect before retrying."
                return ["ok": false, "error": "Wait timed out after \(timeout) ms.\(warning)"]
            }
            try? await Task.sleep(for: .milliseconds(125))
        }
    }
}
