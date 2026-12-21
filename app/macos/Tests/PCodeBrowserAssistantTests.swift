import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import Pcode

/// Accepts TCP connections on localhost and holds them open without replying, so a
/// `navigate` stays in flight deterministically until stopped.
private final class HangingTCPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pcode.tests.hanging-http")
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init() async throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
        }
        let ready: UInt16 = try await withCheckedThrowingContinuation { cont in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    once.done = true
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        port = ready
    }

    func stop() {
        queue.sync {
            listener.newConnectionHandler = nil
            listener.cancel()
            for connection in connections { connection.cancel() }
            connections.removeAll()
        }
    }
}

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
    func titlesConversationFromQuestionOverSelection() {
        let title = PCodeBrowserAssistantWire.title
        #expect(title("  Why does\nthis fail? ", "long copied text") == "Why does this fail?")
        let pasted = String(repeating: "lorem ipsum dolor ", count: 40)
        #expect(title("", pasted) == "About “lorem ipsum dolor lorem ipsum…”")
        #expect(title("", "  short\nbit ") == "About “short bit”")
        #expect(title("", nil) == "Conversation")
        let long = title(String(repeating: "word ", count: 30), nil)
        #expect(long.hasSuffix("…") && long.count <= PCodeBrowserAssistantWire.maxTitleCharacters)
    }

    @Test
    func classifiesActions() {
        #expect(!PCodeBrowserAssistant.needsApproval("snapshot"))
        #expect(!PCodeBrowserAssistant.needsApproval("screenshot"))
        #expect(!PCodeBrowserAssistant.needsApproval("screenshot", params: ["annotate": true]))
        #expect(!PCodeBrowserAssistant.needsApproval("screenshot", params: ["viewport": NSNull()]))
        // A screenshot viewport resizes the tab for good, like resize_viewport.
        #expect(PCodeBrowserAssistant.needsApproval("screenshot", params: ["viewport": "mobile"]))
        #expect(PCodeBrowserAssistant.needsApproval("screenshot", params: ["viewport": ["width": 800, "height": 600]]))
        #expect(PCodeBrowserAssistant.describeAction("screenshot", params: ["viewport": "mobile"])
            == "Resize the viewport to Mobile 390×844 and take a screenshot")
        #expect(PCodeBrowserAssistant.describeAction("screenshot", params: ["viewport": "reset"])
            == "Reset the viewport to responsive and take a screenshot")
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
        settings: PCodeBrowserSettingsStore? = nil,
        trustPrompt: PCodeInspectorBrowserStore.TrustPrompt? = nil
    ) -> PCodeInspectorBrowserStore {
        PCodeInspectorBrowserStore(
            projectPath: "/proj", supportsAgent: supportsAgent, requiresTabConsent: requiresTabConsent,
            settings: settings ?? PCodeBrowserProfileTrustTests.makeSettings(), history: PCodeBrowserProfileTrustTests.makeHistory(),
            trustPrompt: trustPrompt ?? { _, _ in .allowOnce })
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
            conversations: PCodeBrowserAssistantConversationTests.makeConversationStore(),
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
    func loginInvalidatesHeldAndPendingAssistantActions() throws {
        let store = makeStore()
        let tab = store.activeTab
        let (assistant, transport) = makeAssistant([store])
        defer { assistant.shutdown(); store.teardown() }
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.ask(tabIDs: [tab.id], prompt: "Go")
        assistant.submit()
        let turn = try #require(assistant.activeTurnID)
        let params = ["tab_id": tab.id.uuidString]
        assistant.receive(.browserAction(callID: "approve", turnID: turn, action: "click", params: params))
        assistant.pause()
        assistant.receive(.browserAction(callID: "held", turnID: turn, action: "snapshot", params: params))
        let handoff = PCodeBrowserAuthHandoff(store: store, source: tab, origin: URL(string: "https://fixture.invalid/")!, request: UUID())
        handoff.start()
        handoff.stop()
        assistant.resume()
        assistant.respond(.request)
        for id in ["held", "approve"] { #expect(transport.results(id).first?["blocked"] as? Bool == true) }
        assistant.receive(.browserAction(callID: "fresh", turnID: turn, action: "click", params: params))
        #expect(assistant.pendingApproval?.id == "fresh")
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
        #expect(assistant.conversations.records.count == 1)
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
        // The new backend gets the earlier messages first, then the request.
        assistant.receive(.ready(protocol: 2, model: nil, error: nil))
        let types = transport.sent.suffix(2).map { $0["type"] as? String }
        #expect(types == ["load", "send"])
        let messages = try #require(transport.sent.suffix(2).first?["messages"] as? [[String: String]])
        #expect(messages.first?["text"] == "Hi")
        #expect(messages.count == 2)
        #expect(assistant.turns.last?.steps.isEmpty == true)
    }

    @Test @MainActor
    func protocolOneBackendRestartsWithoutHistoryAndSaysSo() throws {
        let store = makeStore()
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.draft = "Hi"
        assistant.submit()
        transport.onExit?("crashed")
        assistant.draft = "Again"
        #expect(assistant.submit())
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        #expect(!transport.sent.contains { $0["type"] as? String == "load" })
        #expect(transport.sent.last?["type"] as? String == "send")
        #expect(assistant.turns.last?.steps.first?.id == "restart")
        #expect(assistant.turns.last?.state == .running)
    }

    @Test @MainActor
    func protocolMismatchStops() {
        let (assistant, transport) = makeAssistant([makeStore()])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 99, model: nil, error: nil))
        #expect(transport.stopped)
        guard case .failed = assistant.connection else { Issue.record("connection"); return }
    }

    // MARK: Isolation, revocation, and stale errors

    @Test @MainActor
    func assistantAllowOnceIsScopedToGrantAndIsolatedFromPaneAgent() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let prompt = PCodeBrowserProfileTrustTests.PromptRecorder()
        let store = makeStore(settings: settings, trustPrompt: prompt.prompt)
        let tab = store.activeTab
        store.setAgentAllowed(true, for: tab)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Hello</p>", base: "https://drift.invalid/")

        // Allow Once covers follow-up actions under the same grant only.
        prompt.answer = .allowOnce
        let grant1 = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let first = await store.performAssistantAction("snapshot", params: ["tab_id": tab.id.uuidString], grant: grant1)
        #expect(first["ok"] as? Bool == true)
        #expect(prompt.hosts == ["drift.invalid"])
        let second = await store.performAssistantAction("snapshot", params: ["tab_id": tab.id.uuidString], grant: grant1)
        #expect(second["ok"] as? Bool == true)
        #expect(prompt.hosts == ["drift.invalid"])

        // Assistant Allow Once does not leak to the pane agent or to a later grant.
        prompt.answer = .block
        let paneBlocked = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(paneBlocked["ok"] as? Bool == false)
        #expect(prompt.hosts == ["drift.invalid", "drift.invalid"])

        let grant2 = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let laterGrantBlocked = await store.performAssistantAction("snapshot", params: ["tab_id": tab.id.uuidString], grant: grant2)
        #expect(laterGrantBlocked["ok"] as? Bool == false)
        #expect(prompt.hosts == ["drift.invalid", "drift.invalid", "drift.invalid"])

        // Pane-agent Allow Once does not leak to the assistant, and assistant revocation
        // never clears or overrides pane-agent trust.
        prompt.answer = .allowOnce
        let paneAllowed = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(paneAllowed["ok"] as? Bool == true)
        let countAfterPane = prompt.hosts.count
        let paneReuse = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(paneReuse["ok"] as? Bool == true)
        #expect(prompt.hosts.count == countAfterPane)

        prompt.answer = .block
        let grant3 = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let assistantBlocked = await store.performAssistantAction("snapshot", params: ["tab_id": tab.id.uuidString], grant: grant3)
        #expect(assistantBlocked["ok"] as? Bool == false)
        #expect(prompt.hosts.count == countAfterPane + 1)
        grant3.revoke()

        let paneStillAllowed = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(paneStillAllowed["ok"] as? Bool == true)
        #expect(prompt.hosts.count == countAfterPane + 1)

        // Changing trust settings invalidates an active grant's Allow Once too.
        prompt.answer = .allowOnce
        let grant4 = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let ok4 = await store.performAssistantAction("snapshot", params: ["tab_id": tab.id.uuidString], grant: grant4)
        #expect(ok4["ok"] as? Bool == true)
        #expect(settings.addBlocked("drift.invalid"))
        prompt.answer = .block
        let blocked4 = await store.performAssistantAction("snapshot", params: ["tab_id": tab.id.uuidString], grant: grant4)
        #expect(blocked4["ok"] as? Bool == false)
    }

    @Test @MainActor
    func cancelRevokesHandoffWaitersAndRebindsStillAllowedWithoutDisturbingPane() async throws {
        let server = try await LocalHTTPServer(pages: ["/page": "<title>Page</title><p>Hi</p>"])
        defer { server.stop() }
        let store = makeStore(requiresTabConsent: false, supportsAgent: false)
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.open(URL(string: "http://127.0.0.1:\(server.port)/page")!)
        try await PCodeBrowserProfileTrustTests.waitUntil { tab.committedURL?.path == "/page" && !tab.webView.isLoading }

        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.ask(tabIDs: [tab.id], prompt: "Help")
        #expect(assistant.submit())
        let turn = try #require(assistant.activeTurnID)

        assistant.receive(.browserAction(
            callID: "h1", turnID: turn, action: "request_human",
            params: ["tab_id": tab.id.uuidString, "reason": "Continue", "resume_on_navigation": true]))
        try await PCodeBrowserProfileTrustTests.waitUntil { tab.isWaitingForHuman }
        #expect(tab.handoff?.resumeOnNavigation == true)
        let stillAllowed = try #require(tab.handoff?.stillAllowed)
        // `stillAllowed` runs outside the action's task and must rebind the assistant grant.
        #expect(stillAllowed())

        // Pane handoff cancellation uses `storeID`, so it does not cancel the assistant's handoff.
        store.cancelAllHumanHandoffs()
        #expect(tab.isWaitingForHuman)

        // Cancelling the assistant cancels its handoff and invalidates `stillAllowed`.
        assistant.cancel()
        #expect(!tab.isWaitingForHuman)
        #expect(tab.handoff == nil)
        #expect(!stillAllowed())
        for _ in 0..<10 { await Task.yield() }
        #expect(transport.results("h1").isEmpty)

        // Revoking a grant cancels its own `waitForResume` without clearing user pause or pane waiters.
        let paneStore = makeStore(requiresTabConsent: true, supportsAgent: true)
        let paneTab = paneStore.activeTab
        paneStore.setAgentAllowed(true, for: paneTab)
        paneStore.takeControl(tabID: paneTab.id)
        let grant = PCodeBrowserAssistantGrant(tabIDs: [paneTab.id])
        let assistantTask = Task { @MainActor in
            await paneStore.performAssistantAction("console_logs", params: ["tab_id": paneTab.id.uuidString], grant: grant)
        }
        let paneTask = Task { @MainActor in
            await paneStore.performRPCAction("console_logs", params: ["tab_id": paneTab.id.uuidString])
        }
        for _ in 0..<20 { await Task.yield() }
        grant.revoke()
        let assistantResult = await assistantTask.value
        #expect(assistantResult["ok"] as? Bool == false)
        #expect(paneTab.isPausedByUser)
        paneStore.resumeAgent(tabID: paneTab.id)
        let paneResult = await paneTask.value
        #expect(paneResult["ok"] as? Bool == true)
    }

    @Test @MainActor
    func cancelWithdrawsTrustPromptWithoutTrustingAndStopsNavigation() async throws {
        // Withdrawing an assistant trust prompt stops an orphaned "Always Allow" from trusting
        // the host, without disturbing a pane-agent prompt queued behind it.
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let prompt = PCodeBrowserProfileTrustTests.PromptRecorder()
        prompt.answer = .alwaysAllow
        prompt.delays = ["orphan.invalid": 20_000_000_000, "pane-ok.invalid": 50_000_000]
        let store = makeStore(settings: settings, trustPrompt: prompt.prompt)
        let assistantTab = store.activeTab
        let paneTab = store.newTab(activate: false)
        store.setAgentAllowed(true, for: paneTab)
        let grant = PCodeBrowserAssistantGrant(tabIDs: [assistantTab.id])
        let start = Date()
        async let assistantNav = store.performAssistantAction(
            "navigate", params: ["tab_id": assistantTab.id.uuidString, "url": "https://orphan.invalid/"], grant: grant)
        try await PCodeBrowserProfileTrustTests.waitUntil { prompt.hosts == ["orphan.invalid"] }
        async let paneNav = store.performRPCAction(
            "navigate", params: ["tab_id": paneTab.id.uuidString, "url": "https://pane-ok.invalid/"])
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(prompt.hosts == ["orphan.invalid"])

        grant.revoke()
        let (assistantResult, _) = await (assistantNav, paneNav)
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(assistantResult["ok"] as? Bool == false)
        #expect(!settings.trust.trusted.contains("orphan.invalid"))
        #expect(settings.trust.trusted.contains("pane-ok.invalid"))

        // Revoking a grant also stops an in-flight navigation belonging to that grant.
        let hanging = try await HangingTCPServer()
        defer { hanging.stop() }
        let navStore = makeStore(requiresTabConsent: false, supportsAgent: false)
        let navTab = navStore.activeTab
        navTab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let navGrant = PCodeBrowserAssistantGrant(tabIDs: [navTab.id])
        let navStart = Date()
        let navTask = Task { @MainActor in
            await navStore.performAssistantAction(
                "navigate", params: ["tab_id": navTab.id.uuidString, "url": "http://127.0.0.1:\(hanging.port)/hang"], grant: navGrant)
        }
        try await PCodeBrowserProfileTrustTests.waitUntil {
            navStore.hasActiveAgentScope(for: navTab.id) && navTab.webView.isLoading
        }
        navGrant.revoke()
        let navResult = await navTask.value
        #expect(Date().timeIntervalSince(navStart) < 10)
        #expect(navResult["ok"] as? Bool == false)
        #expect(!navStore.hasActiveAgentScope(for: navTab.id))
    }

    @Test @MainActor
    func archivedTurnErrorDoesNotFailNewTurnOrRevokeGrant() throws {
        let store = makeStore()
        let shared = store.activeTab
        let (assistant, transport) = makeAssistant([store])
        assistant.warmUp()
        assistant.receive(.ready(protocol: 1, model: "m", error: nil))
        assistant.ask(tabIDs: [shared.id], prompt: "First")
        #expect(assistant.submit())
        let archivedTurn = try #require(assistant.activeTurnID)
        assistant.newConversation()

        // Stale error for an archived turn while idle does not corrupt connection state.
        assistant.receive(.error(turnID: archivedTurn, message: "stale idle"))
        #expect(assistant.connection == .ready(model: "m"))

        assistant.draft = "Second"
        #expect(assistant.submit())
        let activeTurn = try #require(assistant.activeTurnID)
        #expect(activeTurn != archivedTurn)

        // Stale error for an archived turn while a new turn runs leaves the new turn and grant intact.
        assistant.receive(.error(turnID: archivedTurn, message: "late failure"))
        #expect(assistant.activeTurnID == activeTurn)
        #expect(assistant.turns.last?.state == .running)
        #expect(assistant.connection == .ready(model: "m"))
        assistant.receive(.browserAction(callID: "c1", turnID: activeTurn, action: "tabs", params: [:]))
        #expect(transport.results("c1").first?["ok"] as? Bool == true)

        // Untargeted backend errors (`turnID == nil`) still fail the active turn and end its access.
        assistant.receive(.error(turnID: nil, message: "backend error"))
        guard case .failed("backend error") = assistant.turns.last?.state else { Issue.record("not failed"); return }
        #expect(!assistant.isBusy)
        assistant.receive(.browserAction(callID: "c2", turnID: activeTurn, action: "tabs", params: [:]))
        #expect(transport.results("c2").isEmpty)
    }

    @Test @MainActor
    func scopeSnapshotTracksActiveTabStoreTitleAndProfileChanges() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        let storeA = makeStore(settings: settings)
        let storeB = makeStore(settings: settings)
        defer { storeA.teardown(); storeB.teardown() }

        let tabA1 = storeA.activeTab
        tabA1.pageTitle = "Docs"
        let tabA2 = storeA.newTab(activate: false)
        tabA2.pageTitle = "Issues"
        let tabB = storeB.newTab(profileID: work.id, activate: true)
        tabB.pageTitle = "Work Dashboard"

        var activeStore = storeA
        let transport = FakeBrowserAssistantTransport()
        let assistant = PCodeBrowserAssistant(
            source: .init(stores: { [storeA, storeB] }, currentTabID: { activeStore.activeTab.id }),
            makeTransport: { transport }
        )
        assistant.draft = "Summarize"

        let initial = BrowserAssistantScopeSnapshot(assistant: assistant)
        #expect(initial.isFollowingCurrentTab)
        #expect(initial.nextScope.map(\.id) == [tabA1.id])
        #expect(initial.nextScope.first?.title == "Docs")
        #expect(initial.canSend)

        // Switching tabs in the active store updates the snapshot.
        storeA.selectTab(tabA2.id)
        let switchedTab = BrowserAssistantScopeSnapshot(assistant: assistant)
        #expect(switchedTab != initial)
        #expect(switchedTab.nextScope.map(\.id) == [tabA2.id])
        #expect(switchedTab.nextScope.first?.title == "Issues")

        // Updating page title on the active tab updates the chip title.
        tabA2.pageTitle = "Bug #42"
        let retitled = BrowserAssistantScopeSnapshot(assistant: assistant)
        #expect(retitled != switchedTab)
        #expect(retitled.nextScope.first?.title == "Bug #42")

        // Switching active store (e.g. clicking the other split pane) updates the snapshot.
        activeStore = storeB
        let switchedStore = BrowserAssistantScopeSnapshot(assistant: assistant)
        #expect(switchedStore != retitled)
        #expect(switchedStore.nextScope.map(\.id) == [tabB.id])
        #expect(switchedStore.canSend)

        // Disabling agent access on the active tab's profile blocks scope and disables Send.
        settings.setAllowAgent(false, forProfile: work.id)
        let blocked = BrowserAssistantScopeSnapshot(assistant: assistant)
        #expect(blocked != switchedStore)
        #expect(blocked.nextScope.isEmpty)
        #expect(blocked.blockedScope.map(\.id) == [tabB.id])
        #expect(!blocked.canSend)

        // Re-enabling agent access restores scope and Send.
        settings.setAllowAgent(true, forProfile: work.id)
        let restored = BrowserAssistantScopeSnapshot(assistant: assistant)
        #expect(restored == switchedStore)
        #expect(restored.canSend)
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
        #expect(PCodeBrowserAssistant.validateModelSpec("grok:grok-4.7") != nil)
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
        #expect(assistant.conversations.records.count == 1)
        #expect(assistant.modelSwitchWarning == nil)
        #expect(!transport.sent.contains { $0["type"] as? String == "reset" })

        // Different provider must start a new chat, send reset, and warn before any send reaches the new provider.
        #expect(assistant.requiresNewConversationForModel("openai:gpt-5"))
        guard case .startedNewConversation(let model, let warning) = assistant.selectModel("openai:gpt-5") else {
            Issue.record("expected new conversation on cross-provider switch"); return
        }
        #expect(model == "openai:gpt-5")
        #expect(!warning.isEmpty)
        #expect(assistant.modelSwitchWarning == warning)
        #expect(assistant.turns.isEmpty)
        #expect(assistant.conversations.records.count == 1)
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
        #expect(assistant.conversations.records.count == 2)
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
