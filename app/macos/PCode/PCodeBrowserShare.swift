import Foundation

/// Whether a session's agent can drive its browser pane, as `/browser` shows it.
/// `.on` and `.off` come only from the host's `session_state["browser_pane"]`, so
/// the picker never claims a share the host refused.
enum PCodeBrowserShareStatus: Equatable {
    case off
    case on
    /// A `set_browser_pane` request is in flight; `enabling` is what it asked for.
    case pending(enabling: Bool)
    /// The last request was refused or never answered.
    case failed(String)

    /// Host truth wins over a stale failure: a push that turned sharing on clears it.
    static func resolve(hostEnabled: Bool, pending: Bool?, failure: String?) -> Self {
        if let pending { return .pending(enabling: pending) }
        if hostEnabled { return .on }
        if let failure { return .failed(failure) }
        return .off
    }

    /// `set_browser_pane`'s reply (`{"ok", "enabled", "error"}`) or the RPC error.
    /// Nil when the request did what it asked for; else the failure to show.
    static func failure(result: Any?, error: String?, wanted: Bool) -> String? {
        if let error, !error.isEmpty { return error }
        guard let reply = result as? [String: Any] else { return "The session didn't answer." }
        let ok = reply["ok"] as? Bool ?? false
        let enabled = reply["enabled"] as? Bool
        if ok && (enabled == nil || enabled == wanted) { return nil }
        if let message = reply["error"] as? String, !message.isEmpty { return message }
        return wanted ? "Could not share the browser." : "Could not stop sharing the browser."
    }

    var label: String {
        switch self {
        case .off: return "Off"
        case .on: return "On"
        case .pending(let enabling): return enabling ? "Sharing…" : "Stopping…"
        case .failed: return "Failed"
        }
    }
}

/// An external Chrome connection (`/browser launch` or `attach`, typed or from the
/// terminal). Sharing a tab is refused until it is disconnected.
struct PCodeBrowserExternal: Equatable {
    /// Joined the user's own Chrome, which disconnecting leaves open.
    let attached: Bool

    /// Nil when none is active.
    static func decode(_ value: Any?) -> Self? {
        guard let dict = value as? [String: Any], dict["active"] as? Bool == true else { return nil }
        return Self(attached: dict["attached"] as? Bool ?? false)
    }
}

/// The `/browser` picker: every open tab, this session's first, picked in one action
/// to share it with the session. Built from plain values so tests need no window.
enum PCodeBrowserSharePicker {
    static let newTabID = "browser-share:new"
    static let stopID = "browser-share:stop"
    static let disconnectExternalID = "browser-share:disconnect-external"
    /// What disconnecting sends; the host's mode, never shown as one.
    static let disconnectExternalCommand = "/browser off"
    /// What bare `/browser` says where there is no session pane to share into
    /// (Conductor): no host modes, which the app no longer offers.
    static let noPaneMessage = "Run /browser in a coding session to share a tab, or choose Ask agent in Browser."

    /// One open tab as the picker sees it.
    struct Candidate: Equatable {
        let id: UUID
        let title: String
        let url: String
        let profileName: String
        /// The session whose pane holds it, when not this one.
        let sessionName: String?
        /// Already in this session's browser pane.
        let isHere: Bool
        /// Shared with this session's agent (in this pane, with agent consent).
        let isShared: Bool
        /// `PCodeBrowserTabOrder` priority: this session, its project, the rest.
        let priority: Int
    }

    enum Choice: Equatable {
        case share(UUID)
        case shareNewTab
        case stop
        case disconnectExternal
    }

    static func choice(for id: String?) -> Choice? {
        switch id {
        case nil: return nil
        case newTabID: return .shareNewTab
        case stopID: return .stop
        case disconnectExternalID: return .disconnectExternal
        case let id?: return UUID(uuidString: id).map(Choice.share)
        }
    }

    /// The header line: what is shared now, in words a reader can act on.
    static func header(_ status: PCodeBrowserShareStatus, shared: [Candidate]) -> String {
        switch status {
        case .on:
            switch shared.count {
            case 0:
                return "Sharing is on, but no tab is shared. Pick a tab to share it."
            case 1:
                return "Shared with this session: \(shared[0].title). Pick another tab to share it too."
            default:
                let extra = shared.count - 1
                let others = extra == 1 ? "1 other" : "\(extra) others"
                return "Shared with this session (\(shared.count) tabs): \(shared[0].title) and \(others). Pick another tab to share it too."
            }
        case .off:
            return "Not shared. Pick a tab to let this session's agent use it."
        case .pending(let enabling):
            return enabling ? "Sharing…" : "Stopping…"
        case .failed(let message):
            return "Sharing failed: \(message)"
        }
    }

    /// While an external Chrome is connected, the only choice is to disconnect it:
    /// listing tabs would invite a share the host refuses.
    static func externalList(_ external: PCodeBrowserExternal) -> [String: Any] {
        let effect = external.attached
            ? "Your Chrome stays open; the agent loses access."
            : "This may close the Chrome window Pcode opened."
        return PCodeNativeCommands.pickList(
            title: "Share a browser tab",
            header: "An external Chrome is connected to this session. Disconnect it to share a tab here.",
            empty: "No matching actions.",
            selected: disconnectExternalID,
            items: [PCodeNativeCommands.pickItem(
                id: disconnectExternalID, label: "Disconnect external browser", detail: effect,
                search: ["disconnect external browser", "chrome"])],
            enterLabel: "Disconnect")
    }

    static func list(_ candidates: [Candidate], status: PCodeBrowserShareStatus) -> [String: Any] {
        // Stable within a priority band: registry order is recency.
        let ordered = candidates.enumerated().sorted {
            ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset)
        }.map(\.element)
        let isOn = status == .on || status == .pending(enabling: true)
        let shared = isOn ? ordered.filter(\.isShared) : []
        var items = ordered.map { candidate in
            let isShared = isOn && candidate.isShared
            return PCodeNativeCommands.pickItem(
                id: candidate.id.uuidString,
                label: candidate.title,
                detail: detail(candidate, shared: isShared),
                marker: isShared ? "current" : "",
                search: [candidate.title, candidate.url, candidate.profileName, candidate.sessionName ?? ""])
        }
        items.append(PCodeNativeCommands.pickItem(
            id: newTabID, label: "New tab", detail: "Open a blank tab and share it", search: ["new tab"]))
        if isOn {
            items.append(PCodeNativeCommands.pickItem(
                id: stopID, label: "Stop sharing",
                detail: shared.count > 1 ? "The tabs stay open; the agent loses access" : "The tab stays open; the agent loses access",
                search: ["stop sharing", "off"]))
        }
        return PCodeNativeCommands.pickList(
            title: "Share a browser tab",
            header: header(status, shared: shared),
            empty: "No matching tabs.",
            selected: shared.first?.id.uuidString ?? ordered.first?.id.uuidString,
            items: items,
            enterLabel: "Share")
    }

    static func detail(_ candidate: Candidate, shared: Bool) -> String {
        let host = URL(string: candidate.url)?.host
        let place: String
        if shared {
            place = "Shared"
        } else if candidate.isHere {
            place = "In this session"
        } else if let name = candidate.sessionName, !name.isEmpty {
            place = "In \(name)"
        } else {
            place = "Browser"
        }
        return [place, host, candidate.profileName].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// The toast after a share settles.
    static let disconnectExternalMessage = "Disconnecting the external browser. Run /browser again to share a tab."

    static let pageRequestMessage = "The agent is asking to see a page in this tab. Answer it in the browser pane."

    static func outcomeMessage(_ failure: String?, title: String, enabling: Bool, alreadyShared: Bool = false,
                               asksPerPage: Bool = false) -> String {
        if let failure { return enabling ? "Couldn't share \(title): \(failure)" : "Couldn't stop sharing: \(failure)" }
        if enabling && asksPerPage {
            return "Shared \(title). This profile asks before each page: when the agent opens one, choose Allow in the browser pane."
        }
        if enabling && alreadyShared { return "\(title) is already shared with this session." }
        return enabling ? "Shared \(title) with this session." : "Stopped sharing the browser."
    }
}
