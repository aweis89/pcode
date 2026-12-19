import Foundation

struct PCodeGitHubHumanTarget: Sendable {
    let repository: String
    let number: Int
    let headSHA: String
    let baseSHA: String
    let headBranch: String
    let baseBranch: String
    let bot: String
    let human: String
}

enum PCodeGitHubHumanDecision: Sendable {
    case approve
    case requestChanges(String)
}

struct PCodeGitHubHumanReceipt: Sendable {
    let login: String
    let commitSHA: String
    let state: String
    let id: Int
}

enum PCodeGitHubHumanError: LocalizedError {
    case unsupported, keychain, authentication, invalidInput, identity, unavailable, stale, unconfirmed

    var errorDescription: String? {
        switch self {
        case .unsupported: return "Secure reviews require macOS 14 or later, Secure Enclave and local authentication."
        case .keychain: return "Cannot access the saved GitHub credential. Check Keychain access or set it up again."
        case .authentication: return "GitHub credential unlock was cancelled or failed."
        case .invalidInput: return "Check the GitHub account, credential and review details."
        case .identity: return "The authenticated GitHub user does not match the expected human reviewer."
        case .unavailable: return "Could not verify GitHub data. Check connectivity and token permissions."
        case .stale: return "The pull request no longer matches this review. Refresh it before deciding."
        case .unconfirmed: return "Review not confirmed. Check the pull request on GitHub before trying again."
        }
    }
}

protocol PCodeGitHubHumanTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

final class PCodeGitHubHumanHTTP: NSObject, PCodeGitHubHumanTransport, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PCodeGitHubHumanError.unavailable }
        return (data, http)
    }
}

struct PCodeGitHubHumanService: Sendable {
    private typealias Failure = PCodeGitHubHumanError
    private let vault: any PCodeGitHubHumanVault
    private let transport: any PCodeGitHubHumanTransport

    init(vault: any PCodeGitHubHumanVault = PCodeGitHubHumanKeychain(),
         transport: any PCodeGitHubHumanTransport = PCodeGitHubHumanHTTP()) {
        self.vault = vault
        self.transport = transport
    }

    private struct User: Decodable {
        let login: String
        let type: String
        let id: Int
    }

    private struct Pull: Decodable {
        struct Ref: Decodable {
            struct Repository: Decodable { let full_name: String; let id: Int }
            let repo: Repository
            let sha: String
            let ref: String
        }
        let number: Int
        let state: String
        let draft: Bool
        let user: User
        let head: Ref
        let base: Ref
    }

    private struct Review: Decodable {
        let id: Int
        let user: User
        let state: String
        let commit_id: String
        let pull_request_url: String
    }

    private func account(_ login: String) throws -> String {
        guard login.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil else {
            throw Failure.invalidInput
        }
        return login.lowercased()
    }

    private func request<T: Decodable>(_ url: URL, token: String, body: Data? = nil) async throws -> T {
        guard url.scheme == "https", url.host == "api.github.com", url.port == nil,
              !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalidInput }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try Task.checkCancellation()
        do {
            let (data, response) = try await transport.send(request)
            guard response.url == url, response.statusCode == 200 else { throw Failure.unavailable }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            // Never pass server bodies or URL loading errors through to the UI or logs.
            throw body == nil ? Failure.unavailable : Failure.unconfirmed
        }
    }

    private func reviewer(token: String, account: String) async throws -> User {
        let user: User = try await request(URL(string: "https://api.github.com/user")!, token: token)
        guard user.type == "User", user.id > 0, user.login.lowercased() == account else { throw Failure.identity }
        return user
    }

    func setup(token: String, expectedHuman: String) async throws -> String {
        let account = try account(expectedHuman)
        let user = try await reviewer(token: token, account: account)
        try Task.checkCancellation()
        try await vault.save(token, account: account)
        return user.login
    }

    func recheck(expectedHuman: String) async throws -> String {
        let account = try account(expectedHuman)
        let token = try await vault.unlock(account: account, reason: "Verify the GitHub account \(account).")
        return try await reviewer(token: token, account: account).login
    }

    func remove(expectedHuman: String) async throws {
        try await vault.remove(account: account(expectedHuman))
    }

    func submit(target: PCodeGitHubHumanTarget, decision: PCodeGitHubHumanDecision) async throws -> PCodeGitHubHumanReceipt {
        let account = try account(target.human)
        guard target.repository.range(of: #"\A[A-Za-z0-9-]+/(?!\.{1,2}\z)[A-Za-z0-9_.-]+\z"#, options: .regularExpression) != nil,
              target.number > 0, !target.bot.isEmpty, target.bot.lowercased() != account,
              !target.headBranch.isEmpty, !target.baseBranch.isEmpty, target.headBranch != target.baseBranch,
              [target.headSHA, target.baseSHA].allSatisfy({ $0.utf8.count == 40 && $0.allSatisfy(\.isHexDigit) }),
              let url = URL(string: "https://api.github.com/repos/\(target.repository)/pulls/\(target.number)")
        else { throw Failure.invalidInput }

        var payload = ["commit_id": target.headSHA]
        let action: String
        let state: String
        switch decision {
        case .approve:
            payload["event"] = "APPROVE"
            action = "Approve"
            state = "APPROVED"
        case .requestChanges(let comment):
            let body = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { throw Failure.invalidInput }
            payload["event"] = "REQUEST_CHANGES"
            payload["body"] = body
            action = "Request changes on"
            state = "CHANGES_REQUESTED"
        }
        let reason = "\(action) \(target.repository)#\(target.number) at \(target.headSHA.prefix(12)) as \(account)."
        let token = try await vault.unlock(account: account, reason: reason)
        let user = try await reviewer(token: token, account: account)
        let pull: Pull = try await request(url, token: token)
        guard pull.number == target.number, pull.state == "open", !pull.draft,
              pull.user.login.lowercased() == target.bot.lowercased(), pull.user.id != user.id,
              pull.head.repo.full_name == target.repository, pull.base.repo.full_name == target.repository,
              pull.head.repo.id == pull.base.repo.id,
              pull.head.sha == target.headSHA, pull.base.sha == target.baseSHA,
              pull.head.ref.utf8.elementsEqual(target.headBranch.utf8), pull.base.ref.utf8.elementsEqual(target.baseBranch.utf8)
        else { throw Failure.stale }

        let review: Review = try await request(url.appendingPathComponent("reviews"), token: token,
                                               body: JSONEncoder().encode(payload))
        guard review.id > 0, review.user.id == user.id, review.user.login == user.login, review.user.type == "User",
              review.pull_request_url == url.absoluteString, review.commit_id == target.headSHA, review.state == state
        else { throw Failure.unconfirmed }
        return PCodeGitHubHumanReceipt(login: review.user.login, commitSHA: review.commit_id, state: review.state, id: review.id)
    }
}
