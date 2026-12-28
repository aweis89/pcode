import Foundation

/// What a session started with, as the host reports it (`session_context`): the
/// instruction files, skills and MCP servers it loaded, and where it runs. The Files tab
/// shows it while the session has no edits (`SessionStartView`).
struct SessionContext: Equatable, Sendable {
    struct MCPServer: Equatable, Hashable, Sendable, Identifiable {
        var name: String
        /// False for a server that is configured but switched off or failed to start.
        var isEnabled: Bool

        var id: String { name }
    }

    /// Absolute paths of the instruction files (`AGENTS.md` and the like) in the prompt,
    /// outermost first.
    var instructionFiles: [String] = []
    /// Names of the skills the session can load.
    var skills: [String] = []
    var mcpServers: [MCPServer] = []
    /// `"on"`, `"off"`, or `""` when the host doesn't say.
    var sandbox: String = ""
    /// The checked-out git branch, or `""` outside a repository or on a detached head.
    var branch: String = ""
    /// Whether the session's directory is a git worktree rather than the main checkout;
    /// nil until the host has looked.
    var isWorktree: Bool?

    var isEmpty: Bool { self == SessionContext() }

    /// Decodes the `session_context` notify's payload. Missing or mistyped fields keep
    /// their defaults, so an older or newer host never fails the whole message.
    init(payload: [String: Any]) {
        instructionFiles = Self.unique(Self.strings(payload["instruction_files"]))
        skills = Self.unique(Self.strings(payload["skills"]))
        if let servers = payload["mcp_servers"] as? [[String: Any]] {
            mcpServers = servers.compactMap { server in
                guard let name = server["name"] as? String, !name.isEmpty else { return nil }
                return MCPServer(name: name, isEnabled: (server["enabled"] as? Bool) ?? true)
            }
        }
        sandbox = (payload["sandbox"] as? String) ?? ""
        branch = (payload["branch"] as? String) ?? ""
        isWorktree = payload["worktree"] as? Bool
    }

    init() {}

    /// In order, without repeats: the lists are shown by value.
    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func strings(_ value: Any?) -> [String] {
        ((value as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
    }
}
