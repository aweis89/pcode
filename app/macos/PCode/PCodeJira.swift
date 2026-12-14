import Foundation

struct PCodeJiraIssue: Codable, Hashable, Identifiable, Sendable {
    let instance, id, key, title, description, status, priority, updated, url: String
    private let alreadyImported: Bool?
    var imported: Bool { alreadyImported ?? true }

    enum CodingKeys: String, CodingKey {
        case instance, id, key, title, description, status, priority, updated, url
        case alreadyImported = "imported"
    }

    // Task files can also be edited by hand. Never launch an arbitrary URL from one.
    var link: URL? {
        guard instance.range(of: #"\Ahttps://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net\z"#, options: .regularExpression) != nil,
              key.range(of: #"\A[A-Za-z][A-Za-z0-9_]*-[1-9][0-9]*\z"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "\(instance)/browse/\(key)")
    }
}

struct PCodeJiraPage: Decodable, Sendable {
    let issues: [PCodeJiraIssue]
    let cursor: String
}

enum PCodeJira {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // Use the project's login shell/direnv configuration, like session launches.
    // Search text and issue content go through stdin, not shell arguments.
    private static func run(project: String, args: [String], input: Data? = nil) async throws -> String {
        let output = await Task.detached(priority: .userInitiated) {
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = PCodeWorkspaceMode.launchConfig(
                ["task", "-C", project, "import", "jira"] + args, directory: project
            )
            return PCodeProfileStore.runSubprocess(command: launch.command, env: launch.env, stdin: input, timeout: 60)
        }.value
        guard output.status == 0 else {
            throw Failure(message: output.errorMessage ?? "Jira request failed or timed out.")
        }
        // The login shell may print a banner before the CLI's single-line response.
        return output.stdout.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    }

    static func search(project: String, mode: String, query: String, cursor: String) async throws -> PCodeJiraPage {
        let input = try JSONEncoder().encode(["mode": mode, "query": query, "cursor": cursor])
        let result = try await run(project: project, args: ["--picker"], input: input)
        return try JSONDecoder().decode(PCodeJiraPage.self, from: Data(result.utf8))
    }

    static func add(project: String, issues: [PCodeJiraIssue]) async throws -> String {
        let input = try JSONEncoder().encode(["issues": issues])
        return try await run(project: project, args: ["--picker"], input: input)
    }

    static func refresh(project: String, taskID: String) async throws -> PCodeJiraIssue {
        let result = try await run(project: project, args: ["--refresh", taskID])
        return try JSONDecoder().decode(PCodeJiraIssue.self, from: Data(result.utf8))
    }
}
