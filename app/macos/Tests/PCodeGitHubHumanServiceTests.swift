import Foundation
import Testing
@testable import Ghostty

struct PCodeGitHubHumanServiceTests {
    private typealias Failure = PCodeGitHubHumanError
    private let target = PCodeGitHubHumanTarget(repository: "owner/project", number: 7,
                                               headSHA: String(repeating: "a", count: 40),
                                               baseSHA: String(repeating: "b", count: 40),
                                               headBranch: "feature", baseBranch: "main", bot: "author[bot]", human: "Alice")
    private let url = "https://api.github.com/repos/owner/project/pulls/7"
    private let human = #"{"login":"Alice","type":"User","id":40}"#
    private var pull: String {
        """
        {"number":7,"state":"open","draft":false,"user":{"login":"author[bot]","type":"Bot","id":41},
         "head":{"repo":{"full_name":"owner/project","id":11},"sha":"\(target.headSHA)","ref":"feature"},
         "base":{"repo":{"full_name":"owner/project","id":11},"sha":"\(target.baseSHA)","ref":"main"}}
        """
    }
    private var receipt: String {
        """
        {"id":123,"user":\(human),"state":"APPROVED","commit_id":"\(target.headSHA)","pull_request_url":"\(url)"}
        """
    }

    private actor Fake: PCodeGitHubHumanVault, PCodeGitHubHumanTransport {
        var responses: [String]
        var requests: [URLRequest] = []
        var reasons: [String] = []
        var saved: String?
        let cancel: Bool

        init(_ responses: [String], cancel: Bool = false) {
            self.responses = responses
            self.cancel = cancel
        }

        nonisolated var service: PCodeGitHubHumanService { .init(vault: self, transport: self) }

        func save(_ token: String, account: String) {
            #expect(token == "fixture")
            saved = account
        }

        func remove(account: String) {
            #expect(account == saved)
            saved = nil
        }

        func unlock(account: String, reason: String) throws -> String {
            #expect(account == "alice")
            reasons.append(reason)
            if cancel { throw Failure.authentication }
            return "fixture"
        }

        func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            guard !responses.isEmpty else { throw URLError(.timedOut) }
            let response = responses.removeFirst()
            let url = try #require(request.url)
            let http = try #require(HTTPURLResponse(url: url, statusCode: response == "redirect" ? 307 : 200,
                                                    httpVersion: nil, headerFields: nil))
            return (Data(response.utf8), http)
        }
    }

    @Test func setupVerifiesIdentityBeforeSavingAndRechecksOnDemand() async throws {
        let fake = Fake([human, human])
        let service = fake.service
        let login = try await service.setup(token: "fixture", expectedHuman: "ALICE")
        #expect(login == "Alice")
        #expect(await fake.saved == "alice")
        let checked = try await service.recheck(expectedHuman: login)
        #expect(checked == login)
        #expect(await fake.reasons.count == 1)
        try await service.remove(expectedHuman: login)
        #expect(await fake.saved == nil)
        #expect(await fake.requests.map { $0.url?.path } == ["/user", "/user"])
    }

    @Test func wrongAccountBotOrRedirectNeverSavesOrReviews() async {
        for response in [human.replacingOccurrences(of: "Alice", with: "Eve"),
                         human.replacingOccurrences(of: "User", with: "Bot"), "redirect"] {
            let fake = Fake([response, response])
            await #expect(throws: Failure.self) { try await fake.service.setup(token: "fixture", expectedHuman: "Alice") }
            #expect(await fake.saved == nil)
            await #expect(throws: Failure.self) { try await fake.service.submit(target: target, decision: .approve) }
            #expect(await fake.requests.map { $0.httpMethod } == ["GET", "GET"])
        }
    }

    @Test func eachDecisionUnlocksAndRefreshesBeforePostingTheReviewedCommit() async throws {
        let changes = receipt.replacingOccurrences(of: "APPROVED", with: "CHANGES_REQUESTED")
        let fake = Fake([human, pull, receipt, human, pull, changes])
        let approved = try await fake.service.submit(target: target, decision: .approve)
        #expect(approved.login == "Alice" && approved.commitSHA == target.headSHA)
        #expect(approved.id == 123 && approved.state == "APPROVED")
        let changed = try await fake.service.submit(target: target, decision: .requestChanges(" fix this\n"))
        #expect(changed.state == "CHANGES_REQUESTED")
        let reasons = await fake.reasons
        #expect(reasons.count == 2 && reasons.first != reasons.last)
        let requests = await fake.requests
        let urls = ["https://api.github.com/user", url, url + "/reviews"]
        #expect(requests.map { $0.url?.absoluteString } == urls + urls)
        let posts = requests.filter { $0.httpMethod == "POST" }
        let bodies = try posts.map { try JSONDecoder().decode([String: String].self, from: #require($0.httpBody)) }
        #expect(bodies == [["commit_id": target.headSHA, "event": "APPROVE"],
                           ["commit_id": target.headSHA, "event": "REQUEST_CHANGES", "body": "fix this"]])
    }

    @Test func emptyDecisionOrCancelledUnlockStopsBeforeNetwork() async {
        let fake = Fake([], cancel: true)
        await #expect(throws: Failure.invalidInput) {
            try await fake.service.submit(target: target, decision: .requestChanges(" \n\t"))
        }
        #expect(await fake.reasons.isEmpty)
        await #expect(throws: Failure.authentication) { try await fake.service.submit(target: target, decision: .approve) }
        #expect(await fake.requests.isEmpty)
    }

    @Test func staleOrMisdirectedReviewNeverPosts() async {
        for (field, replacement) in [("open", "closed"), ("false", "true"), ("7", "8"), ("author[bot]", "Alice"),
                                     ("41", "40"), ("owner/project", "other/project"), ("feature", "other"),
                                     ("main", "trunk"), (target.headSHA, target.baseSHA), (target.baseSHA, target.headSHA),
                                     (#""id":11},"sha":"aaaa"#, #""id":12},"sha":"aaaa"#)] {
            let fake = Fake([human, pull.replacingOccurrences(of: field, with: replacement)])
            await #expect(throws: Failure.stale) { try await fake.service.submit(target: target, decision: .approve) }
            #expect(await fake.requests.count == 2)
        }
    }

    @Test func failedOrUnverifiedReceiptsAreNeverRetried() async {
        for response in [[], ["redirect"], ["{}"], [receipt.replacingOccurrences(of: "Alice", with: "Eve")],
                         [receipt.replacingOccurrences(of: target.headSHA, with: target.baseSHA)],
                         [receipt.replacingOccurrences(of: url, with: url + "0")],
                         [receipt.replacingOccurrences(of: "APPROVED", with: "PENDING")]] {
            let fake = Fake([human, pull] + response)
            await #expect(throws: Failure.unconfirmed) { try await fake.service.submit(target: target, decision: .approve) }
            #expect(await fake.requests.count == 3)
        }
    }
}
