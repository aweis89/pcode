import AppKit
import Foundation
import Testing
@testable import Ghostty

@MainActor
final class FakeBrowserAssistantTransport: PCodeBrowserAssistantTransport {
    var onMessage: ((PCodeBrowserAssistantWire.Incoming) -> Void)?
    var onExit: ((String?) -> Void)?
    var started = 0
    var stopped = false
    var sent: [[String: Any]] = []

    func start() { started += 1 }
    func send(_ message: [String: Any]) { sent.append(message) }
    func stop() { stopped = true }

    func results(_ callID: String) -> [[String: Any]] {
        sent.filter { $0["type"] as? String == "browser_result" && $0["call_id"] as? String == callID }
            .compactMap { $0["result"] as? [String: Any] }
    }
}

struct PCodeBrowserAssistantTests {
    // MARK: Wire

    @Test
    func parsesBackendMessages() {
        guard case .ready(1, let model, let error)? = PCodeBrowserAssistantWire.parse(
            ["type": "ready", "protocol": 1, "model": "anthropic:x"]) else { Issue.record("ready"); return }
        #expect(model == "anthropic:x")
        #expect(error == nil)
        guard case .ready(_, _, let failure)? = PCodeBrowserAssistantWire.parse(
            ["type": "ready", "protocol": 1, "error": "No default model"]) else { Issue.record("ready error"); return }
        #expect(failure == "No default model")
        guard case .browserAction("c1", "t1", "snapshot", let params)? = PCodeBrowserAssistantWire.parse(
            ["type": "browser_action", "call_id": "c1", "turn_id": "t1", "action": "snapshot", "params": ["tab_id": "x"]])
        else { Issue.record("browser_action"); return }
        #expect(params["tab_id"] as? String == "x")
        guard case .done("t1", "hi", true)? = PCodeBrowserAssistantWire.parse(
            ["type": "done", "turn_id": "t1", "text": "hi", "cancelled": true]) else { Issue.record("done"); return }
        guard case .error(nil, "boom")? = PCodeBrowserAssistantWire.parse(["type": "error", "turn_id": NSNull(), "message": "boom"])
        else { Issue.record("error"); return }
        #expect(PCodeBrowserAssistantWire.parse(["type": "from_the_future"]) == nil)
        #expect(PCodeBrowserAssistantWire.parse(["type": "browser_action", "call_id": "c1"]) == nil)
    }

    @Test
    func encodesSendAndQuotesSelection() throws {
        let id = UUID()
        let data = try #require(PCodeBrowserAssistantWire.encode(PCodeBrowserAssistantWire.send(turnID: "t1", text: "hi", tabIDs: [id])))
        #expect(data.last == 0x0A)
        let obj = try #require(try JSONSerialization.jsonObject(with: data.dropLast()) as? [String: Any])
        #expect(obj["type"] as? String == "send")
        #expect(obj["tab_ids"] as? [String] == [id.uuidString])
        #expect(obj["model"] is NSNull)

        #expect(PCodeBrowserAssistantWire.promptText("  Why? ", selection: nil) == "Why?")
        #expect(PCodeBrowserAssistantWire.promptText("Why?", selection: "a\nb") == "Why?\n\nSelected text on the page:\n> a\n> b")
        let long = String(repeating: "x", count: PCodeBrowserAssistantWire.maxSelectionCharacters + 50)
        #expect(PCodeBrowserAssistantWire.promptText("", selection: long).hasPrefix("Explain this selection."))
        #expect(PCodeBrowserAssistantWire.promptText("q", selection: long).count < long.count + 60)
    }

    @Test
    func classifiesActions() {
        #expect(!PCodeBrowserAssistant.needsApproval("snapshot"))
        #expect(!PCodeBrowserAssistant.needsApproval("screenshot"))
        #expect(PCodeBrowserAssistant.needsApproval("click"))
        #expect(PCodeBrowserAssistant.needsApproval("navigate"))
        #expect(PCodeBrowserAssistant.needsApproval("fill_form"))
        for action in ["new_tab", "switch_tab", "close_tab", "upload", "downloads", "open", "cancel_handoff"] {
            #expect(!PCodeInspectorBrowserStore.assistantActions.contains(action))
        }
        #expect(PCodeBrowserAssistant.stepName("browser_scroll_to") == "Scroll to")
        #expect(PCodeBrowserAssistant.describeAction("navigate", params: ["url": "https://u:p@example.com/a#f"]) == "Open https://example.com/a")
    }

    // MARK: Store grant

    @MainActor
    private func makeStore(
        requiresTabConsent: Bool = true, supportsAgent: Bool = true,
        settings: PCodeBrowserSettingsStore? = nil
    ) -> PCodeInspectorBrowserStore {
        PCodeInspectorBrowserStore(
            projectPath: "/proj", supportsAgent: supportsAgent, requiresTabConsent: requiresTabConsent,
            settings: settings ?? PCodeBrowserProfileTrustTests.makeSettings(), history: PCodeBrowserProfileTrustTests.makeHistory(),
            trustPrompt: { _, _ in .allowOnce })
    }

    /// WebKit's navigation gate runs outside the action's task; it must judge by the grant,
    /// or every page load in the agent-less Global Browser is cancelled.
    @Test @MainActor
    func grantCoversNavigationsInAgentlessBrowser() async throws {
        let server = try await LocalHTTPServer(pages: ["/next": "<title>Next</title><h1>Next</h1>"])
        defer { server.stop() }
        let store = makeStore(requiresTabConsent: false, supportsAgent: false)
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let grant = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let url = "http://127.0.0.1:\(server.port)/next"
        let result = await store.performAssistantAction("navigate", params: ["tab_id": tab.id.uuidString, "url": url], grant: grant)
        #expect(result["ok"] as? Bool == true, "\(result)")
        #expect(tab.currentURLString == url)
        #expect(!store.hasActiveAgentScope(for: tab.id))
    }

    @Test @MainActor
    func blockedProfileTabsAndSelectionsStayPrivate() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        settings.setAllowAgent(false, forProfile: work.id)
        let store = makeStore(settings: settings)
        let open = store.activeTab
        let locked = store.newTab(profileID: work.id, activate: false)
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))

        assistant.ask(tabIDs: [locked.id], selection: "secret", prompt: "Explain")
        #expect(assistant.selection == nil)
        #expect(assistant.nextScope.isEmpty)
        #expect(assistant.blockedScope.map(\.id) == [locked.id])
        #expect(!assistant.submit())
        #expect(!assistant.shareableTabs.filter(\.agentAllowed).contains { $0.id == locked.id })

        // A selection from an allowed tab travels with it, even after re-picking the tab.
        assistant.ask(tabIDs: [open.id], selection: "public", prompt: "Explain")
        #expect(assistant.selection == "public")
        assistant.removeFromScope(open.id)
        assistant.addToScope(open.id)
        #expect(assistant.submit())
        let text = try #require(transport.sent.last?["text"] as? String)
        #expect(text.contains("public"))
    }

    @Test @MainActor
    func explicitScopeNeverFallsBackToCurrentTab() {
        let store = makeStore()
        let current = store.activeTab
        let picked = store.newTab(activate: false)
        let (assistant, _) = makeAssistant([store], current: current.id)
        assistant.ask(tabIDs: [picked.id], prompt: "Go")
        store.closeTab(picked.id)
        #expect(!assistant.isFollowingCurrentTab)
        #expect(assistant.nextScope.isEmpty)
        #expect(!assistant.canSend)

        assistant.followCurrentTab()
        #expect(assistant.nextScope.map(\.id) == [current.id])
        let other = store.newTab(activate: false)
        assistant.ask(tabIDs: [other.id])
        assistant.removeFromScope(other.id)
        #expect(assistant.nextScope.isEmpty)
    }

    @Test @MainActor
    func grantAuthorizesOnlyItsOwnCallsAndTabs() async {
        let store = makeStore()
        let shared = store.activeTab
        let other = store.newTab(activate: false)
        let grant = PCodeBrowserAssistantGrant(tabIDs: [shared.id])

        let ok = await store.performAssistantAction("console_logs", params: ["tab_id": shared.id.uuidString], grant: grant)
        #expect(ok["ok"] as? Bool == true)
        #expect(ok["tab_id"] as? String == shared.id.uuidString)

        // Sharing with the assistant shares nothing with the pane's own agent.
        #expect(!store.isAgentAllowed(shared))
        let pane = await store.performRPCAction("console_logs", params: ["tab_id": shared.id.uuidString])
        #expect(pane["ok"] as? Bool == false)

        let outside = await store.performAssistantAction("console_logs", params: ["tab_id": other.id.uuidString], grant: grant)
        #expect(outside["ok"] as? Bool == false)
        let noTab = await store.performAssistantAction("console_logs", params: [:], grant: grant)
        #expect(noTab["ok"] as? Bool == false)
        let tabMgmt = await store.performAssistantAction("new_tab", params: ["tab_id": shared.id.uuidString], grant: grant)
        #expect(tabMgmt["ok"] as? Bool == false)
        #expect(store.tabs.count == 2)

        grant.revoke()
        let revoked = await store.performAssistantAction("console_logs", params: ["tab_id": shared.id.uuidString], grant: grant)
        #expect(revoked["ok"] as? Bool == false)
    }

    @Test @MainActor
    func paneConsentDoesNotWidenAGrant() async {
        let store = makeStore()
        let consented = store.newTab(activate: false)
        store.setAgentAllowed(true, for: consented)
        let grant = PCodeBrowserAssistantGrant(tabIDs: [store.tabs[0].id])
        let result = await store.performAssistantAction("console_logs", params: ["tab_id": consented.id.uuidString], grant: grant)
        #expect(result["ok"] as? Bool == false)
        #expect(store.isAgentAllowed(consented))
    }

    @Test @MainActor
    func grantWorksInAgentlessGlobalBrowser() async {
        let store = makeStore(requiresTabConsent: false, supportsAgent: false)
        let tab = store.activeTab
        let grant = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let result = await store.performAssistantAction("console_logs", params: ["tab_id": tab.id.uuidString], grant: grant)
        #expect(result["ok"] as? Bool == true)
        #expect(!store.isAgentAllowed(tab))
    }

    // MARK: Model

    @MainActor
    private func makeAssistant(_ stores: [PCodeInspectorBrowserStore], current: UUID? = nil)
        -> (PCodeBrowserAssistant, FakeBrowserAssistantTransport)
    {
        let transport = FakeBrowserAssistantTransport()
        let assistant = PCodeBrowserAssistant(
            source: .init(stores: { stores }, currentTabID: { current ?? stores.first?.activeTab.id }),
            makeTransport: { transport })
        return (assistant, transport)
    }

    @Test @MainActor
    func capturesScopeAtSendAndQueuesUntilReady() throws {
        let store = makeStore()
        let first = store.activeTab
        let (assistant, transport) = makeAssistant([store])
        assistant.ask(tabIDs: [], prompt: "Summarize")
        #expect(assistant.isPresented)
        #expect(assistant.draft == "Summarize")
        #expect(assistant.isFollowingCurrentTab)
        #expect(assistant.submit())
        #expect(transport.sent.isEmpty)  // Not ready yet.
        assistant.receive(.ready(protocol: 1, model: "m", error: nil))
        let send = try #require(transport.sent.first)
        #expect(send["tab_ids"] as? [String] == [first.id.uuidString])
        #expect(assistant.isBusy)
        #expect(!assistant.submit())  // One request at a time.
    }

    @Test @MainActor
    func rejectsOutOfScopeAndGatesPageChanges() async throws {
        let store = makeStore()
        let shared = store.activeTab
        let other = store.newTab(activate: false)
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.ask(tabIDs: [shared.id], prompt: "Go")
        assistant.submit()
        let turn = try #require(assistant.activeTurnID)

        assistant.receive(.browserAction(callID: "c1", turnID: turn, action: "snapshot", params: ["tab_id": other.id.uuidString]))
        #expect(transport.results("c1").first?["ok"] as? Bool == false)

        assistant.receive(.browserAction(callID: "c2", turnID: turn, action: "upload", params: ["tab_id": shared.id.uuidString]))
        #expect(transport.results("c2").first?["ok"] as? Bool == false)

        assistant.receive(.browserAction(callID: "c3", turnID: turn, action: "click", params: ["tab_id": shared.id.uuidString, "ref": "@e1"]))
        #expect(assistant.pendingApproval?.id == "c3")
        #expect(transport.results("c3").isEmpty)
        assistant.respond(.deny)
        #expect(transport.results("c3").first?["denied"] as? Bool == true)
        #expect(assistant.pendingApproval == nil)

        assistant.receive(.browserAction(callID: "c4", turnID: "stale", action: "snapshot", params: ["tab_id": shared.id.uuidString]))
        #expect(transport.results("c4").isEmpty)

        assistant.receive(.browserAction(callID: "c5", turnID: turn, action: "tabs", params: [:]))
        let tabs = try #require(transport.results("c5").first?["tabs"] as? [[String: Any]])
        #expect(tabs.map { $0["id"] as? String } == [shared.id.uuidString])
    }

    @Test @MainActor
    func pauseHoldsActionsAndCancelEndsAccess() async throws {
        let store = makeStore()
        let shared = store.activeTab
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.ask(tabIDs: [shared.id], prompt: "Go")
        assistant.submit()
        let turn = try #require(assistant.activeTurnID)

        assistant.pause()
        assistant.receive(.browserAction(callID: "c1", turnID: turn, action: "click", params: ["tab_id": shared.id.uuidString]))
        #expect(assistant.pendingApproval == nil)
        assistant.resume()
        #expect(assistant.pendingApproval?.id == "c1")
        // Approving while paused runs nothing.
        assistant.pause()
        assistant.respond(.once)
        #expect(assistant.pendingApproval?.id == "c1")
        #expect(transport.results("c1").isEmpty)
        assistant.resume()

        assistant.cancel()
        #expect(assistant.pendingApproval == nil)
        #expect(!assistant.isBusy)
        #expect(transport.sent.contains { $0["type"] as? String == "cancel" && $0["turn_id"] as? String == turn })
        assistant.receive(.browserAction(callID: "c2", turnID: turn, action: "snapshot", params: ["tab_id": shared.id.uuidString]))
        #expect(transport.results("c2").isEmpty)
        assistant.receive(.done(turnID: turn, text: "", cancelled: true))
        #expect(assistant.turns.last?.state == .cancelled)
    }

    @Test @MainActor
    func streamsAnswerAndArchivesOnNewConversation() throws {
        let store = makeStore()
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.draft = "Hi"
        assistant.submit()
        let turn = try #require(assistant.activeTurnID)
        assistant.receive(.toolCall(turnID: turn, callID: "x", name: "browser_snapshot"))
        assistant.receive(.toolResult(turnID: turn, callID: "x", ok: true, summary: "Read page"))
        assistant.receive(.textDelta(turnID: turn, text: "Hel"))
        assistant.receive(.textDelta(turnID: turn, text: "lo"))
        #expect(assistant.turns.last?.answer == "Hello")
        #expect(assistant.turns.last?.steps.first?.name == "Snapshot")
        assistant.receive(.done(turnID: turn, text: "Hello!", cancelled: false))
        #expect(assistant.turns.last?.state == .done)
        #expect(assistant.turns.last?.answer == "Hello!")

        assistant.newConversation()
        #expect(assistant.turns.isEmpty)
        #expect(assistant.archive.count == 1)
        #expect(transport.sent.last?["type"] as? String == "reset")
    }

    @Test @MainActor
    func backendExitFailsTheRequestAndRestartsOnNextSend() throws {
        let store = makeStore()
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.draft = "Hi"
        assistant.submit()
        transport.onExit?("crashed")
        guard case .failed("crashed") = assistant.turns.last?.state else { Issue.record("not failed"); return }
        #expect(!assistant.isBusy)
        assistant.draft = "Again"
        #expect(assistant.submit())
        #expect(transport.started == 2)
        #expect(assistant.turns.last?.steps.first?.id == "restart")
    }

    @Test @MainActor
    func protocolMismatchStops() {
        let (assistant, transport) = makeAssistant([makeStore()])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 99, model: nil, error: nil))
        #expect(transport.stopped)
        guard case .failed = assistant.connection else { Issue.record("connection"); return }
    }

    // MARK: Model selection

    @Test
    func validatesAndFiltersCompatibleModels() {
        let safeChain = PCodeFallbackChainInfo(name: "fast", members: ["claude:claude-sonnet-4-6", "openai:gpt-5"])
        let unsafeChain = PCodeFallbackChainInfo(name: "mixed", members: ["claude:claude-sonnet-4-6", "antigravity:gemini-4-neon"])

        #expect(PCodeBrowserAssistant.validateModelSpec("claude:claude-sonnet-4-6") == nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("anthropic@work:claude-sonnet-4-5") == nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("chain:fast", chains: [safeChain, unsafeChain]) == nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("antigravity:gemini-4-neon") != nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("antigravity@work:gemini-4-neon") != nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("team:pair") != nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("chain:mixed", chains: [safeChain, unsafeChain]) != nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("bogus:model") != nil)
        #expect(PCodeBrowserAssistant.validateModelSpec("openai:gpt 5") != nil)

        let catalog = PCodeFallbackCatalog(
            chains: [safeChain, unsafeChain],
            models: [
                "antigravity:gemini-4-neon",
                "claude:claude-sonnet-4-6",
                "team:pair",
                "openai:gpt-5",
                "claude:claude-sonnet-4-6",
            ],
            providers: ["claude": "Claude Code", "openai": "OpenAI", "antigravity": "Antigravity"]
        )
        let fromCatalog = PCodeBrowserAssistant.compatibleModels(catalog: catalog)
        #expect(fromCatalog.models == ["claude:claude-sonnet-4-6", "openai:gpt-5"])
        #expect(fromCatalog.chains.map(\.name) == ["fast"])

        let fromCache = PCodeBrowserAssistant.compatibleModels(
            catalog: nil,
            cachedModels: ["antigravity:gemini-4-neon", "team:pair", "chain:fast", "openai:gpt-5"]
        )
        #expect(fromCache.models == ["openai:gpt-5"])
        #expect(fromCache.chains.isEmpty)
    }

    @Test @MainActor
    func recoversFromUnavailableOrMissingDefaultWithoutSession() throws {
        let store = makeStore()
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(
            protocol: 1,
            model: "antigravity:gemini-4-neon",
            error: "Cannot use antigravity:gemini-4-neon in Browser assistant"
        ))
        #expect(assistant.needsModelOverride)
        guard case .failed = assistant.connection else { Issue.record("expected failed connection"); return }

        // Rejects unsafe override and stays unchanged.
        guard case .rejected = assistant.selectModel("antigravity:gemini-4-neon") else {
            Issue.record("expected rejection"); return
        }
        #expect(assistant.selectedModel == nil)
        #expect(assistant.needsModelOverride)

        // Safe override recovers immediately and is sent per message.
        #expect(assistant.selectModel("claude:claude-sonnet-4-6") == .applied(model: "claude:claude-sonnet-4-6"))
        #expect(!assistant.needsModelOverride)
        #expect(assistant.connection == .ready(model: "claude:claude-sonnet-4-6"))
        assistant.draft = "Summarize"
        #expect(assistant.submit())
        let send = try #require(transport.sent.last)
        #expect(send["model"] as? String == "claude:claude-sonnet-4-6")

        // Also recovers when backend reports no saved default model at all.
        let (noDefault, noDefaultTransport) = makeAssistant([store])
        noDefault.warmUp()
        noDefault.receive(.ready(protocol: 1, model: nil, error: "No default model is saved; choose one in Settings."))
        #expect(noDefault.needsModelOverride)
        #expect(noDefault.selectModel("openai:gpt-5") == .applied(model: "openai:gpt-5"))
        #expect(noDefault.connection == .ready(model: "openai:gpt-5"))
        noDefault.draft = "Check page"
        #expect(noDefault.submit())
        #expect(noDefaultTransport.sent.last?["model"] as? String == "openai:gpt-5")
    }

    @Test @MainActor
    func crossProviderModelSwitchStartsNewChatWithWarningAndResetsHistory() throws {
        let store = makeStore()
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: "anthropic:claude-sonnet-4-5", error: nil))

        // First turn preserves the saved default (model: null).
        assistant.draft = "First"
        #expect(assistant.submit())
        let firstTurn = try #require(assistant.activeTurnID)
        #expect(transport.sent.last?["model"] is NSNull)
        assistant.receive(.done(turnID: firstTurn, text: "Answer 1", cancelled: false))

        // Same provider keeps existing conversation without reset or warning.
        #expect(!assistant.requiresNewConversationForModel("anthropic:claude-opus-4-6"))
        #expect(assistant.selectModel("anthropic:claude-opus-4-6") == .applied(model: "anthropic:claude-opus-4-6"))
        #expect(assistant.turns.count == 1)
        #expect(assistant.archive.isEmpty)
        #expect(assistant.modelSwitchWarning == nil)
        #expect(!transport.sent.contains { $0["type"] as? String == "reset" })

        // Different provider must archive, send reset, and warn before any send reaches the new provider.
        #expect(assistant.requiresNewConversationForModel("openai:gpt-5"))
        guard case .startedNewConversation(let model, let warning) = assistant.selectModel("openai:gpt-5") else {
            Issue.record("expected new conversation on cross-provider switch"); return
        }
        #expect(model == "openai:gpt-5")
        #expect(!warning.isEmpty)
        #expect(assistant.modelSwitchWarning == warning)
        #expect(assistant.turns.isEmpty)
        #expect(assistant.archive.count == 1)
        #expect(transport.sent.last?["type"] as? String == "reset")

        assistant.draft = "Second"
        #expect(assistant.submit())
        let secondTurn = try #require(assistant.activeTurnID)
        let secondSend = try #require(transport.sent.last)
        #expect(secondSend["type"] as? String == "send")
        #expect(secondSend["model"] as? String == "openai:gpt-5")
        assistant.receive(.done(turnID: secondTurn, text: "Answer 2", cancelled: false))

        // Reverting back to saved default (Anthropic) from OpenAI also resets with warning.
        #expect(assistant.requiresNewConversationForModel(nil))
        guard case .startedNewConversation(let reverted, _) = assistant.selectModel(nil) else {
            Issue.record("expected new conversation reverting to default across providers"); return
        }
        #expect(reverted == "anthropic:claude-sonnet-4-5")
        #expect(assistant.selectedModel == nil)
        #expect(assistant.turns.isEmpty)
        #expect(assistant.archive.count == 2)
        #expect(transport.sent.last?["type"] as? String == "reset")

        assistant.draft = "Third"
        #expect(assistant.submit())
        #expect(transport.sent.last?["model"] is NSNull)
    }

    @Test @MainActor
    func providerBoundaryIsFailClosedForUnknownAndAccountChanges() throws {
        #expect(PCodeBrowserAssistant.crossesProvider(from: "anthropic@work:claude-sonnet-4-5", to: "anthropic@personal:claude-sonnet-4-5"))
        #expect(PCodeBrowserAssistant.crossesProvider(from: "anthropic:claude-sonnet-4-5", to: "chain:fast"))
        #expect(PCodeBrowserAssistant.crossesProvider(from: nil, to: "openai:gpt-5"))
        #expect(!PCodeBrowserAssistant.crossesProvider(from: "chain:fast", to: "chain:fast"))

        // Active conversation whose prior default model wasn't reported still resets on switch.
        let store = makeStore()
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.draft = "Hi"
        #expect(assistant.submit())
        let turn = try #require(assistant.activeTurnID)
        assistant.receive(.done(turnID: turn, text: "Hey", cancelled: false))
        #expect(assistant.requiresNewConversationForModel("openai:gpt-5"))
        guard case .startedNewConversation = assistant.selectModel("openai:gpt-5") else {
            Issue.record("expected reset when prior provider is unknown"); return
        }
        #expect(transport.sent.last?["type"] as? String == "reset")
    }
}
