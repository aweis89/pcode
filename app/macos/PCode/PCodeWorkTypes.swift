import Foundation

struct PCodeWorkCatalog: Decodable, Sendable {
    struct Definition: Decodable, Sendable {
        let slug, name, description, icon, scope, markdown, version: String
        let board, inbox: Bool
    }

    struct Proposal: Decodable, Identifiable, Sendable {
        let id, slug, diff, markdown: String
    }

    struct Revision: Decodable, Identifiable, Sendable {
        let id, created_at, diff: String
    }

    enum Policy: String, Decodable, Sendable { case never, suggest, auto }
    let types: [Definition]
    let policy: Policy
    let proposals: [Proposal]
}

/// Fields are only a starting point. Never reconstruct an existing file from discovery metadata.
struct PCodeWorkDraft {
    var name = ""
    var objective = ""
    var workflow = ""
    var involve = ""
    var result = ""

    static func validSlug(_ slug: String) -> Bool {
        slug.utf8.count <= 64 && slug.range(of: #"\A[a-z0-9]+(-[a-z0-9]+)*\z"#, options: .regularExpression) != nil
    }

    var suggestedSlug: String {
        let words = name.lowercased().split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
        return String(words.joined(separator: "-").prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    var markdown: String {
        let title = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return """
        ---
        name: \(title)
        ---

        ## Objective
        \(objective)

        ## Workflow
        \(workflow)

        ## When to involve me
        \(involve)

        ## Result
        \(result)

        """
    }
}

enum PCodeWorkPrompt {
    case start(String), fromSession, describe

    func command(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .start(let slug):
            guard PCodeWorkDraft.validSlug(slug), !text.isEmpty else { return nil }
            return "/work \(slug) \(text)"
        case .fromSession: return text.isEmpty ? "/work-from-session" : "/work-from-session \(text)"
        case .describe: return text.isEmpty ? nil : "/add-work-type \(text)"
        }
    }
}

/// The project is fixed when the sheet opens. Use the existing stdin-capable runner with
/// explicit --project, not a shell in the checkout (which could load its environment).
struct PCodeWorkCLI: Sendable {
    let project: String
    var trusted: @Sendable (String) -> Bool = { PCodeFolderTrust.shared.isTrusted($0) }
    var run: PCodeCLIRunner = { PCodeProfileStore.runPcodeCLI($0, stdin: $1) }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    enum Mutation: Sendable {
        case save(slug: String, version: String, markdown: String)
        case restore(slug: String, id: String, version: String)
        case accept(String), reject(String), policy(PCodeWorkCatalog.Policy)
    }

    private func invoke(_ args: [String], markdown: String? = nil) throws -> Data {
        guard project.hasPrefix("/"), trusted(project) else {
            throw Failure("Trust this project before managing its work types.")
        }
        let output = run(["work", "--project", project] + args, markdown.map { Data($0.utf8) })
        guard output.status == 0 else { throw Failure(output.errorMessage ?? "Work command failed (\(output.status)).") }
        return Data(output.stdout.utf8)
    }

    func catalog() throws -> PCodeWorkCatalog {
        try JSONDecoder().decode(PCodeWorkCatalog.self, from: invoke(["catalog", "--json"]))
    }

    func history(_ slug: String) throws -> [PCodeWorkCatalog.Revision] {
        try JSONDecoder().decode([PCodeWorkCatalog.Revision].self, from: invoke(["history", slug, "--json"]))
    }

    func apply(_ mutation: Mutation) throws {
        switch mutation {
        case .save(let slug, let version, let markdown):
            _ = try invoke(["save", slug, "--version", version], markdown: markdown)
        case .restore(let slug, let id, let version):
            _ = try invoke(["restore", slug, id, "--version", version])
        case .accept(let id): _ = try invoke(["accept", id])
        case .reject(let id): _ = try invoke(["reject", id])
        case .policy(let policy): _ = try invoke(["policy", policy.rawValue])
        }
    }
}
