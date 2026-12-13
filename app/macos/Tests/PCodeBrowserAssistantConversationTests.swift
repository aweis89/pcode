import Foundation
import Testing
@testable import Ghostty

/// Saved Browser assistant conversations: the store on disk, resuming (with no permission
/// carried over), the provider boundary for resumed chats, and the activity summary.
struct PCodeBrowserAssistantConversationTests {
    /// A store in a throwaway directory, never the user's.
    @MainActor
    static func makeConversationStore(cap: Int = PCodeBrowserAssistantConversationStore.cap) -> PCodeBrowserAssistantConversationStore {
        PCodeBrowserAssistantConversationStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-browser-assistant-conversations-\(UUID().uuidString)"),
            cap: cap)
    }

    @MainActor
    private func makeBrowserStore() -> PCodeInspectorBrowserStore {
        PCodeInspectorBrowserStore(
            projectPath: "/proj", supportsAgent: true, requiresTabConsent: true,
            settings: PCodeBrowserProfileTrustTests.makeSettings(), history: PCodeBrowserProfileTrustTests.makeHistory(),
            trustPrompt: { _, _ in .allowOnce })
    }

    @MainActor
    private func makeAssistant(
        _ store: PCodeInspectorBrowserStore, conversations: PCodeBrowserAssistantConversationStore
    ) -> (PCodeBrowserAssistant, FakeBrowserAssistantTransport) {
        let transport = FakeBrowserAssistantTransport()
        let assistant = PCodeBrowserAssistant(
            source: .init(stores: { [store] }, currentTabID: { store.activeTab.id }),
            conversations: conversations, makeTransport: { transport })
        return (assistant, transport)
    }

    private func record(
        _ title: String, updated: TimeInterval, model: String? = "anthropic:x", prompt: String = "Question",
        answer: String = "Answer", pages: [PCodeBrowserAssistantPage] = []
    ) -> PCodeBrowserAssistantRecord {
        let date = Date(timeIntervalSince1970: updated)
        let turn = PCodeBrowserAssistantRecord.Turn(
            prompt: prompt, selection: nil, answer: answer, steps: [], state: .done, error: nil, startedAt: date, pages: pages)
        return PCodeBrowserAssistantRecord(
            id: UUID(), title: title, createdAt: date, updatedAt: date, model: model, turns: [turn])
    }

    // MARK: Store

    @Test @MainActor
    func savesPrivateFilesReloadsAndPrunesOldest() throws {
        let store = Self.makeConversationStore(cap: 2)
        let a = record("Alpha", updated: 1), b = record("Beta", updated: 2), c = record("Gamma", updated: 3)
        store.save(a)
        store.save(b)
        store.save(c)
        store.flush()
        #expect(store.records.map(\.title) == ["Gamma", "Beta"])
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: a.id).path))

        let file = try FileManager.default.attributesOfItem(atPath: store.fileURL(for: c.id).path)
        #expect((file[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: store.directory.path)
        #expect((dir[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        // A fresh store (an app restart) reads the same records back.
        let reloaded = PCodeBrowserAssistantConversationStore(directory: store.directory)
        #expect(reloaded.records == store.records)

        reloaded.delete(id: c.id)
        reloaded.flush()
        #expect(reloaded.records.map(\.title) == ["Beta"])
        #expect(!FileManager.default.fileExists(atPath: reloaded.fileURL(for: c.id).path))
        reloaded.deleteAll()
        reloaded.flush()
        #expect(reloaded.records.isEmpty)
        let left = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        #expect(left.isEmpty)
    }

    @Test @MainActor
    func searchMatchesTitleHostsQuestionsAndAnswers() throws {
        let store = Self.makeConversationStore()
        let page = try #require(PCodeBrowserAssistantPage.make(title: "Recipes", url: "https://cooking.example.com/pie"))
        store.save(record("Pie crust", updated: 1, prompt: "How flaky?", answer: "Use cold butter", pages: [page]))
        store.save(record("Café hours", updated: 2))
        #expect(store.search("").count == 2)
        #expect(store.search("cooking.example").map(\.title) == ["Pie crust"])
        #expect(store.search("BUTTER flaky").map(\.title) == ["Pie crust"])
        #expect(store.search("cafe").map(\.title) == ["Café hours"])
        #expect(store.search("pie missing").isEmpty)
    }

    @Test
    func pagesDropCredentialsTokensAndNonWebURLs() throws {
        let page = try #require(PCodeBrowserAssistantPage.make(
            title: "  Inbox\nnew ", url: "https://user:pw@mail.example.com/inbox?access_token=s3cret&folder=a#top"))
        #expect(page.title == "Inbox new")
        #expect(!page.url.contains("s3cret") && !page.url.contains("user:pw") && !page.url.contains("#top"))
        #expect(page.host == "mail.example.com")
        #expect(PCodeBrowserAssistantPage.make(title: "x", url: "file:///etc/passwd") == nil)
        #expect(PCodeBrowserAssistantPage.make(title: "x", url: "about:blank") == nil)
        #expect(PCodeBrowserAssistantPage.make(title: "", url: "https://a.example/")?.title == "a.example")
    }

    @Test
    func boundedClipsTurnsAndDropsOldestPastByteCap() throws {
        let huge = String(repeating: "x", count: PCodeBrowserAssistantRecord.maxAnswerCharacters * 2)
        var big = record("Big", updated: 1, answer: huge)
        big.turns = Array(repeating: big.turns[0], count: 40)
        let bounded = big.bounded()
        #expect(bounded.turns.allSatisfy { $0.answer.count <= PCodeBrowserAssistantRecord.maxAnswerCharacters + 1 })
        let data = try PCodeBrowserAssistantConversationStore.encoder().encode(bounded)
        #expect(data.count <= PCodeBrowserAssistantRecord.maxBytes)
        #expect(bounded.turns.count < 40 && !bounded.turns.isEmpty)
    }

    @Test
    func resumeMessagesFoldStepsAndOutcomesIntoText() {
        var saved = record("T", updated: 1, prompt: "Read it", answer: "It says hi")
        saved.turns[0].selection = "quoted"
        saved.turns[0].steps = [.init(name: "Snapshot", summary: "Read page", ok: true)]
        saved.turns.append(.init(
            prompt: "Click", selection: nil, answer: "", steps: [], state: .failed, error: "boom",
            startedAt: Date(), pages: []))
        let messages = saved.resumeMessages
        #expect(messages.map { $0["role"] } == ["user", "assistant", "user", "assistant"])
        #expect(messages[0]["text"]?.contains("> quoted") == true)
        #expect(messages[1]["text"] == "Browser steps:\n- Snapshot (ok): Read page\n\nIt says hi")
        #expect(messages[3]["text"]?.contains("boom") == true)
    }

    // MARK: Resume

    /// Runs one finished turn on a page with a credential in its URL, then "restarts"
    /// with a new assistant on the same store.
    @MainActor
    private func savedConversation() throws
        -> (store: PCodeInspectorBrowserStore, conversations: PCodeBrowserAssistantConversationStore, id: UUID)
    {
        let browser = makeBrowserStore()
        browser.activeTab.pageTitle = "Orders"
        browser.activeTab.currentURLString = "https://me:pw@shop.example.com/orders?session=abc123&page=2"
        let conversations = Self.makeConversationStore()
        let (assistant, _) = makeAssistant(browser, conversations: conversations)
        assistant.warmUp()
        assistant.receive(.ready(protocol: 2, model: "anthropic:claude-sonnet-4-5", error: nil))
        assistant.draft = "What did I order?"
        #expect(assistant.submit())
        let turn = try #require(assistant.activeTurnID)
        assistant.receive(.toolCall(turnID: turn, callID: "c1", name: "browser_snapshot"))
        assistant.receive(.toolResult(turnID: turn, callID: "c1", ok: true, summary: "Read page"))
        assistant.receive(.done(turnID: turn, text: "A teapot.", cancelled: false))
        assistant.shutdown()
        conversations.flush()
        return (browser, PCodeBrowserAssistantConversationStore(directory: conversations.directory), assistant.conversationID)
    }

    @Test @MainActor
    func savedConversationSurvivesRestartWithoutSecrets() throws {
        let (_, conversations, id) = try savedConversation()
        let saved = try #require(conversations.record(id: id))
        #expect(saved.title == "What did I order?")
        #expect(saved.model == "anthropic:claude-sonnet-4-5")
        #expect(saved.turns.first?.answer == "A teapot.")
        #expect(saved.turns.first?.steps.first?.name == "Snapshot")
        let page = try #require(saved.pages.first)
        #expect(page.title == "Orders")
        #expect(page.host == "shop.example.com")
        let raw = try String(contentsOf: conversations.fileURL(for: id), encoding: .utf8)
        #expect(!raw.contains("abc123") && !raw.contains("me:pw"))
    }

    @Test @MainActor
    func resumeCarriesNoPermissionsAndLoadsHistoryBeforeTheNextSend() throws {
        let (browser, conversations, id) = try savedConversation()
        let (assistant, transport) = makeAssistant(browser, conversations: conversations)
        assistant.warmUp()
        assistant.receive(.ready(protocol: 2, model: "anthropic:claude-sonnet-4-5", error: nil))
        assistant.resumeConversation(UUID())  // unknown: ignored
        #expect(assistant.turns.isEmpty)
        assistant.resumeConversation(id)
        #expect(transport.sent.map { $0["type"] as? String } == ["reset"])
        transport.sent.removeAll()

        #expect(assistant.conversationID == id)
        #expect(assistant.turns.count == 1 && assistant.turns[0].restored)
        #expect(assistant.turns[0].answer == "A teapot.")
        #expect(assistant.restoredPages.map(\.host) == ["shop.example.com"])
        #expect(assistant.activity.isEmpty)
        // Nothing is shared until the user picks a tab, not even the current one.
        assistant.draft = "And when does it ship?"
        #expect(!assistant.isFollowingCurrentTab)
        #expect(assistant.nextScope.isEmpty)
        #expect(!assistant.canSend)
        #expect(!assistant.submit())
        #expect(transport.sent.isEmpty)

        // Reopen opens a new tab but shares nothing.
        let before = browser.tabs.count
        let reopened = try #require(assistant.reopen(assistant.restoredPages[0]))
        #expect(browser.tabs.count == before + 1)
        #expect(assistant.nextScope.isEmpty)

        assistant.addToScope(reopened)
        #expect(assistant.submit())
        #expect(transport.sent.map { $0["type"] as? String } == ["load", "send"])
        let messages = try #require(transport.sent[0]["messages"] as? [[String: String]])
        #expect(messages.map { $0["role"] } == ["user", "assistant"])
        #expect(messages[0]["text"] == "What did I order?")
        #expect(messages[1]["text"]?.hasSuffix("A teapot.") == true)
        let encoded = String(decoding: PCodeBrowserAssistantWire.encode(transport.sent[0]) ?? Data(), as: UTF8.self)
        #expect(!encoded.contains(reopened.uuidString) && !encoded.contains("tab_ids"))
        #expect(transport.sent[1]["tab_ids"] as? [String] == [reopened.uuidString])
        #expect(assistant.restoredPages.isEmpty)
        #expect(assistant.pendingApproval == nil)
        // The resumed conversation keeps its id, so it is saved in place.
        let turn = try #require(assistant.activeTurnID)
        assistant.receive(.done(turnID: turn, text: "Tomorrow.", cancelled: false))
        #expect(conversations.records.count == 1)
        #expect(conversations.record(id: id)?.turns.count == 2)
        #expect(assistant.activity.map(\.state) == [.done])
    }

    @Test @MainActor
    func sendBeforeReadyWaitsForTheModelThenLoadsHistory() throws {
        let (browser, conversations, id) = try savedConversation()
        let (assistant, transport) = makeAssistant(browser, conversations: conversations)
        assistant.resumeConversation(id)
        assistant.followCurrentTab()
        assistant.draft = "Next"
        // The backend hasn't said which model it would use: held, not sent and not reset.
        #expect(assistant.submit())
        #expect(transport.started == 1)
        #expect(assistant.turns.count == 1)
        assistant.receive(.ready(protocol: 2, model: "anthropic:claude-sonnet-4-5", error: nil))
        #expect(transport.sent.map { $0["type"] as? String } == ["load", "send"])
        #expect(assistant.conversationID == id)
        #expect(assistant.turns.count == 2)

        // Same after the backend dies: the next Send restarts it and waits again.
        transport.onExit?("crashed")
        assistant.draft = "Again"
        #expect(assistant.submit())
        #expect(transport.started == 2)
        assistant.receive(.ready(protocol: 2, model: "anthropic:claude-sonnet-4-5", error: nil))
        #expect(transport.sent.suffix(2).map { $0["type"] as? String } == ["load", "send"])
        #expect(assistant.conversationID == id)
    }

    @Test @MainActor
    func resumedConversationAcrossProvidersStartsFresh() throws {
        let (browser, conversations, id) = try savedConversation()
        let (assistant, transport) = makeAssistant(browser, conversations: conversations)
        assistant.warmUp()
        assistant.receive(.ready(protocol: 2, model: "openai:gpt-5", error: nil))
        assistant.resumeConversation(id)
        #expect(transport.sent.last?["type"] as? String == "reset")
        #expect(assistant.requiresNewConversationForModel(nil))
        assistant.followCurrentTab()
        assistant.draft = "Continue"
        #expect(assistant.submit())
        #expect(transport.sent.suffix(2).map { $0["type"] as? String } == ["reset", "send"])
        #expect(!transport.sent.contains { $0["type"] as? String == "load" })
        #expect(assistant.conversationID != id)
        #expect(assistant.turns.count == 1 && !assistant.turns[0].restored)
        #expect(assistant.modelSwitchWarning != nil)
    }

    @Test @MainActor
    func resumedConversationWithUnknownModelNeverCarriesHistory() throws {
        let browser = makeBrowserStore()
        let conversations = Self.makeConversationStore()
        let saved = record("Old", updated: 1, model: nil)
        conversations.save(saved)
        let (assistant, transport) = makeAssistant(browser, conversations: conversations)
        assistant.warmUp()
        assistant.receive(.ready(protocol: 2, model: "anthropic:x", error: nil))
        assistant.resumeConversation(saved.id)
        assistant.followCurrentTab()
        assistant.draft = "Hi"
        #expect(assistant.submit())
        #expect(!transport.sent.contains { $0["type"] as? String == "load" })
        #expect(assistant.conversationID != saved.id)

        // Also when `ready` comes after the resume: the unknown model is never backfilled.
        let (late, lateTransport) = makeAssistant(browser, conversations: conversations)
        late.resumeConversation(saved.id)
        late.warmUp()
        late.receive(.ready(protocol: 2, model: "anthropic:x", error: nil))
        late.followCurrentTab()
        late.draft = "Hi"
        #expect(late.submit())
        #expect(!lateTransport.sent.contains { $0["type"] as? String == "load" })
        #expect(late.conversationID != saved.id)
        #expect(late.modelSwitchWarning != nil)
    }

    @Test @MainActor
    func anotherWindowCannotSaveADeletedConversationBack() throws {
        let browser = makeBrowserStore()
        let conversations = Self.makeConversationStore()
        let (windowA, _) = makeAssistant(browser, conversations: conversations)
        let (windowB, _) = makeAssistant(browser, conversations: conversations)
        windowA.warmUp()
        windowA.receive(.ready(protocol: 2, model: "anthropic:x", error: nil))
        windowA.draft = "Hi"
        #expect(windowA.submit())
        let turn = try #require(windowA.activeTurnID)
        #expect(conversations.records.count == 1)

        windowB.deleteConversation(windowA.conversationID)
        windowA.receive(.done(turnID: turn, text: "Hello", cancelled: false))
        #expect(conversations.records.isEmpty)

        windowA.newConversation()
        windowA.draft = "Again"
        #expect(windowA.submit())
        let second = try #require(windowA.activeTurnID)
        windowB.deleteAllConversations()
        windowA.receive(.done(turnID: second, text: "Hi", cancelled: false))
        windowA.shutdown()
        conversations.flush()
        #expect(conversations.records.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: conversations.directory.path).isEmpty)
    }

    @Test @MainActor
    func deletingTheCurrentConversationStartsFreshAndClearAllEmptiesTheStore() throws {
        let (browser, conversations, id) = try savedConversation()
        let other = record("Other", updated: 0)
        conversations.save(other)
        let (assistant, transport) = makeAssistant(browser, conversations: conversations)
        assistant.warmUp()
        assistant.receive(.ready(protocol: 2, model: "anthropic:claude-sonnet-4-5", error: nil))
        assistant.resumeConversation(id)
        assistant.deleteConversation(id)
        #expect(assistant.turns.isEmpty)
        #expect(assistant.conversationID != id)
        #expect(assistant.isFollowingCurrentTab)
        #expect(conversations.records.map(\.id) == [other.id])
        #expect(transport.sent.last?["type"] as? String == "reset")

        assistant.deleteAllConversations()
        conversations.flush()
        #expect(conversations.records.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: conversations.directory.path).isEmpty)
    }

    @Test @MainActor
    func protocolOneBackendResumesWithoutHistory() throws {
        let (browser, conversations, id) = try savedConversation()
        let (assistant, transport) = makeAssistant(browser, conversations: conversations)
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: "anthropic:claude-sonnet-4-5", error: nil))
        assistant.resumeConversation(id)
        assistant.followCurrentTab()
        assistant.draft = "Next"
        #expect(assistant.submit())
        #expect(transport.sent.map { $0["type"] as? String } == ["reset", "send"])
        #expect(assistant.turns.last?.steps.first?.id == "restart")
        #expect(assistant.turns.last?.state == .running)
    }

    // MARK: Activity

    @Test @MainActor
    func activityTracksRequestState() throws {
        let browser = makeBrowserStore()
        let tab = browser.activeTab
        let (assistant, _) = makeAssistant(browser, conversations: Self.makeConversationStore())
        assistant.warmUp()
        assistant.receive(.ready(protocol: 2, model: nil, error: nil))
        assistant.draft = "Click the button"
        #expect(assistant.submit())
        let turn = try #require(assistant.activeTurnID)
        #expect(assistant.activity.map(\.state) == [.running])
        #expect(assistant.activity.first?.tabIDs == [tab.id])
        #expect(assistant.activity.first?.title == "Click the button")

        assistant.receive(.browserAction(callID: "c1", turnID: turn, action: "click", params: ["tab_id": tab.id.uuidString, "ref": "@e1"]))
        #expect(assistant.activity.first?.state == .waitingApproval)
        assistant.pause()
        #expect(assistant.activity.first?.state == .paused)
        assistant.resume()
        #expect(assistant.activity.first?.state == .waitingApproval)
        assistant.respond(.deny)
        #expect(assistant.activity.first?.state == .running)
        assistant.receive(.error(turnID: turn, message: "nope"))
        #expect(assistant.activity.first?.state == .failed)
    }
}
