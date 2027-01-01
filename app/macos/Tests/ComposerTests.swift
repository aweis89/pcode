import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// The native composer's host protocol: RPC framing, mirrored state, spawn output and keys.
struct ComposerTests {
    /// A session counts as viewed while any mounted view of it is on screen: a peek and
    /// the pane can both show it, and one going away leaves the other's answer.
    @Test @MainActor func sessionIsViewedWhileAnyViewIsOnScreen() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = UUID(), peek = UUID()
        #expect(!session.isViewed)
        session.setViewer(pane, visible: false)
        #expect(!session.isViewed)
        session.setViewer(peek, visible: true)
        #expect(session.isViewed)
        session.setViewer(pane, visible: true)
        session.setViewer(peek, visible: nil)
        #expect(session.isViewed)
        session.setViewer(pane, visible: nil)
        #expect(!session.isViewed)
    }

    @Test @MainActor func remountKeepsTypingInTheFocusedPrompt() throws {
        let session = ComposerSession(directory: FileManager.default.temporaryDirectory.path,
                                      resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        let editor = session.editor
        content.addSubview(editor)
        session.focus()
        let text = editor.textView
        text.insertText("ac", replacementRange: text.selectedRange())
        text.setSelectedRange(NSRange(location: 1, length: 0))

        editor.removeFromSuperview()
        content.addSubview(editor)
        #expect(window.firstResponder === text)
        if let target = window.firstResponder as? NSTextView {
            target.insertText("b", replacementRange: target.selectedRange())
        }
        #expect(text.string == "abc")

        // A new keyboard owner or a cancelled request wins over a transient remount.
        let other = NSTextView(frame: content.bounds)
        content.addSubview(other)
        editor.removeFromSuperview()
        window.makeFirstResponder(other)
        content.addSubview(editor)
        #expect(window.firstResponder === other)

        session.focus()
        editor.removeFromSuperview()
        session.clearPendingFocus()
        content.addSubview(editor)
        #expect(window.firstResponder !== text)
    }

    @Test @MainActor func expandedOverviewRejectsImmediateAndDeferredParentFocus() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: nil)
        let overview = pane.agentsStore.overview
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        let editor = session.editor
        content.addSubview(editor)
        pane.focusInput()
        #expect(window.firstResponder === editor.textView)

        // Selection may have already focused the editor before the expanded grid appears.
        overview.toggleExpanded()
        pane.setAgentOverviewMounted(true)
        #expect(window.firstResponder !== editor.textView)
        window.makeFirstResponder(editor.textView)
        #expect(window.firstResponder !== editor.textView)
        let card = NSTextView(frame: content.bounds)
        content.addSubview(card)
        window.makeFirstResponder(card)
        pane.focusInput()
        #expect(window.firstResponder === card)

        // A deferred request made while visible must recheck coverage at window attachment.
        editor.removeFromSuperview()
        overview.toggleExpanded()
        overview.setComposerVisibleWhileDocked(true)
        session.focus()
        overview.toggleExpanded()
        content.addSubview(editor)
        #expect(window.firstResponder === card)

        // Peek/alongside have no grid, even when this session remembers expanded mode.
        editor.removeFromSuperview()
        pane.setAgentOverviewMounted(false)
        content.addSubview(editor)
        #expect(window.firstResponder === card)
        pane.focusInput()
        #expect(window.firstResponder === editor.textView)
        pane.setAgentOverviewMounted(true)
        overview.toggleExpanded()
        pane.focusInput()
        #expect(window.firstResponder === editor.textView)

        // Docking tucks the composer away, which rejects focus and drops stale wantsFocus.
        overview.open()
        pane.setAgentOverviewMounted(true)
        #expect(overview.hidesComposerWhenDocked)
        #expect(window.firstResponder !== editor.textView)
        window.makeFirstResponder(card)
        editor.removeFromSuperview()
        pane.focusInput()
        overview.setComposerVisibleWhileDocked(true)
        content.addSubview(editor)
        #expect(window.firstResponder === card)
        pane.focusInput()
        #expect(window.firstResponder === editor.textView)
    }

    @Test @MainActor func tuckedComposerRevealsAndDefersModelAndFilePickers() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: nil)
        let overview = pane.agentsStore.overview
        overview.canDock = true
        overview.open()
        pane.setAgentOverviewMounted(true)
        #expect(overview.hidesComposerWhenDocked)

        session.openModelPicker()
        #expect(overview.composerVisibleWhileDocked)
        #expect(session.pendingPopover == .model)
        #expect(session.modelPopover == nil)

        session.pendingPopover = nil
        overview.toggleComposerWhileDocked()
        #expect(overview.hidesComposerWhenDocked)
        session.openFilePicker()
        #expect(overview.composerVisibleWhileDocked)
        #expect(session.pendingPopover == .file)
        #expect(session.filePicker == nil)
    }

    @Test @MainActor func emptyComposerHintDoesNotGrowNarrowEditors() {
        let editor = ComposerEditorView()
        #expect(editor.textView.placeholder == "Message pcode… / for commands and skills, @ for files")
        #expect(editor.textView.accessibilityPlaceholderValue() == editor.textView.placeholder)
        let height = editor.contentHeight
        for width in [CGFloat(140), 240, 400] {
            editor.setFrameSize(NSSize(width: width, height: height))
            editor.layoutSubtreeIfNeeded()
            #expect(editor.contentHeight == height)
            #expect(editor.textView.string.isEmpty)
        }
    }

    @Test @MainActor func scrolledComposerClipsTextShortOfTheBorder() {
        let editor = ComposerEditorView()
        editor.setFrameSize(NSSize(width: 300, height: 120))
        editor.tile()
        let clip = editor.contentView.frame
        #expect(clip.minY == ComposerEditorView.clipInset)
        #expect(clip.height == 120 - 2 * ComposerEditorView.clipInset)
        // Short drafts keep the same total padding as before.
        #expect(editor.textView.textContainerInset.height + ComposerEditorView.clipInset
            == ComposerEditorView.verticalInset)
        // Clicks and drops in the bands outside the clip view still go to the text.
        let inset = ComposerEditorView.clipInset
        #expect(editor.hitTest(NSPoint(x: 150, y: inset / 2)) === editor.textView)
        #expect(editor.hitTest(NSPoint(x: 150, y: 120 - inset / 2)) === editor.textView)
        #expect(editor.registeredDraggedTypes.contains(.fileURL))
    }

    @Test func modelPillShowsTheModelThatAnsweredWhenTheProviderSwapsIt() throws {
        var state = HostClientState()
        state.applySession(["model": "claude:claude-opus-5-6", "served_model": "claude:claude-haiku-5-5"])
        #expect(state.model == "claude:claude-opus-5-6")
        let display = try #require(NativeSessionPaneContent.modelPillDisplay(
            model: state.model, team: nil, servedModel: state.servedModel))
        #expect(display.model == "Haiku 5.5")
        let tooltip = NativeSessionPaneContent.modelPillTooltip(
            model: state.model, team: nil, rateLimitFallbackFrom: "", interactive: true,
            servedModel: state.servedModel)
        #expect(tooltip.hasPrefix("claude:claude-haiku-5-5 is answering, not claude:claude-opus-5-6."))

        state.applySession(["model": "claude:claude-opus-5-6", "served_model": ""])
        #expect(state.servedModel.isEmpty)
        var seed = SessionSeed(model: "claude:claude-opus-5-6")
        #expect(!ClosedSessionComposerTray.toolbarContent(seed: seed, modelDisplay: nil, effortLabel: nil).isFallback)
        seed.servedModel = "claude:claude-haiku-5-5"
        #expect(ClosedSessionComposerTray.toolbarContent(seed: seed, modelDisplay: nil, effortLabel: nil).isFallback)
    }

    @Test @MainActor func composerLabelsKeepDetailsAvailableWithoutExtraChrome() {
        let editor = ComposerEditorView()
        #expect(editor.textView.toolTip?.contains("⇧↩") == true)
        #expect(NativeSessionPaneContent.modelLabel("gpt-6.3-astra") == "GPT-6.3 Astra")
        #expect(NativeSessionPaneContent.modelLabel("custom-local") == "custom-local")
        #expect(NativeSessionPaneContent.modelLabel("claude-opus-5-5") == "Opus 5.5")
        #expect(NativeSessionPaneContent.modelLabel("claude-opus-latest") == "Opus (latest)")
        #expect(NativeSessionPaneContent.modelLabel("claude-sonnet-4-5-20250929") == "Sonnet 4.5")
        #expect(NativeSessionPaneContent.modelLabel("claude-opus-4-20250514") == "Opus 4")
        #expect(NativeSessionPaneContent.modelLabel("claude-3-5-sonnet-20241022") == "claude-3-5-sonnet-20241022")
        #expect(NativeSessionPaneContent.modelLabel("gemini-3.1-pro-preview") == "Gemini 3.1 Pro Preview")
        #expect(NativeSessionPaneContent.modelLabel("gemini-helium") == "gemini-helium")
        #expect(NativeSessionPaneContent.modelLabel("grok-4.7") == "Grok 4.7")
        // The provider stays beside the short name: `claude` and `anthropic` serve the same model.
        let display = NativeSessionPaneContent.modelPillDisplay(model: "anthropic:claude-opus-5-5", team: nil)
        #expect(display?.provider == "anthropic" && display?.model == "Opus 5.5")
        #expect(NativeSessionPaneContent.contextUsageHelp("42k/200k") == "Context window: 42k of 200k tokens used")
        #expect(NativeSessionPaneContent.contextLabel("33.9k/?") == "33.9k tokens")
        #expect(NativeSessionPaneContent.contextLabel("~42k/200k") == "~42k/200k")
        let tooltip = NativeSessionPaneContent.modelPillTooltip(
            model: "provider:short", team: nil, rateLimitFallbackFrom: "other:original", interactive: true)
        #expect(tooltip.contains("provider:short"))
        #expect(tooltip.contains("other:original"))
    }

    @Test func modelPillDisplayIncludesProviderForSingleModels() {
        #expect(
            NativeSessionPaneContent.modelPillDisplay(model: "anthropic:claude-opus-4-6", team: nil)
                == ComposerModelPillDisplay(
                    provider: "anthropic", model: "Opus 4.6", isTeam: false, worker: nil)
        )
        #expect(
            NativeSessionPaneContent.modelPillDisplay(model: "openai-codex@work:gpt-5.4", team: nil)
                == ComposerModelPillDisplay(
                    provider: "openai-codex@work", model: "GPT-5.4", isTeam: false, worker: nil)
        )
        #expect(
            NativeSessionPaneContent.modelPillDisplay(model: "ollama:llama3:8b", team: nil)
                == ComposerModelPillDisplay(
                    provider: "ollama", model: "llama3:8b", isTeam: false, worker: nil)
        )
        #expect(
            NativeSessionPaneContent.modelPillDisplay(model: "custom-local", team: nil)
                == ComposerModelPillDisplay(
                    provider: nil, model: "custom-local", isTeam: false, worker: nil)
        )
        #expect(NativeSessionPaneContent.modelPillDisplay(model: "   ", team: nil) == nil)

        let team = ModelTeamInfo(
            name: "duo", lead: "claude:claude-opus-4-6", worker: "openai-codex:gpt-5.4")
        #expect(
            NativeSessionPaneContent.modelPillDisplay(model: team.lead, team: team)
                == ComposerModelPillDisplay(
                    provider: "claude", model: "Opus 4.6", isTeam: true, worker: "gpt-5.4")
        )
    }

    private func wire(_ line: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    @Test @MainActor func mcpConfirmationRequiresAnExplicitCurrentAnswer() throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }
        var replies: [String] = []
        let message = String(repeating: "**literal**\n", count: 200) + "end"
        func request() throws -> UUID {
            let args = ["test\nserver", message + "\u{202e}", UUID().uuidString]
            HostRequests.mcpConfirm(args: args, session: session) {
                replies.append($0)
            }
            let card = try #require(session.pendingApproval)
            #expect(card.mcpServer == "test\\u{a}server")
            #expect(card.message == message + "\\u{202e}")
            return card.id
        }
        let stale = try request()
        #expect(replies.isEmpty)
        let current = try request()
        session.resolveApproval(.accept, id: stale)
        #expect(replies == ["cancel"])
        session.resolveApproval(.decline, id: current)
        session.resolveApproval(.accept, id: try request())
        _ = try request()
        session.cancel()
        #expect(session.pendingApproval == nil)
        #expect(replies == ["cancel", "decline", "accept", "cancel"])
        HostRequests.mcpConfirm(args: ["server", "missing token"], session: session) { replies.append($0) }
        #expect(replies == ["cancel", "decline", "accept", "cancel", "cancel"])
    }

    @Test @MainActor func mcpDismissCancelsOnlyTheMatchingRequest() throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }
        let client = HostRPCClient()
        func dismiss(_ token: String) {
            HostRequests.handle(id: 1, method: "mcp_dismiss", args: [token], kwargs: [:],
                                     session: session, client: client)
        }
        var replies: [String] = []
        for token in ["old", "current"] {
            HostRequests.mcpConfirm(args: ["server", "message", token], session: session) {
                replies.append($0)
            }
        }
        let current = try #require(session.pendingApproval).id
        dismiss("old")
        #expect(session.pendingApproval?.id == current)
        #expect(replies == ["cancel"])
        dismiss("current")
        #expect(session.pendingApproval == nil)
        session.resolveApproval(.accept, id: current)
        #expect(replies == ["cancel", "cancel"])

        HostRequests.handle(id: 2, method: "confirm", args: [], kwargs: [:], session: session, client: client)
        let ordinary = try #require(session.pendingApproval).id
        dismiss("current")
        #expect(session.pendingApproval?.id == ordinary)
    }

    /// Each button answers for itself, and a question the agent gave up on goes away
    /// without touching the one shown after it.
    @Test @MainActor func aBrowserRequestReportsThePick() throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }
        var replies: [String] = []
        func ask(_ id: String) {
            session.askForBrowser(id: id, reason: "look\u{202e}") {
                replies.append($0["choice"] as? String ?? "none given")
            }
        }
        for (choice, reply) in [
            (PendingApproval.Choice.accept, "live"), (.alternative, "own"), (.decline, "none"), (.cancel, "none given"),
        ] {
            ask("a")
            let card = try #require(session.pendingApproval)
            #expect(card.detail == "What for: look\\u{202e}")
            session.resolveApproval(choice, id: card.id)
            #expect(replies.last == reply)
        }
        ask("b")
        let card = try #require(session.pendingApproval).id
        ask("c")  // Never replaces the one shown.
        #expect(replies.last == "none given" && session.pendingApproval?.id == card)
        #expect(!session.endBrowserRequest(id: "a"))
        #expect(session.pendingApproval?.id == card)
        #expect(session.endBrowserRequest(id: "b"))
        #expect(session.pendingApproval == nil && replies.count == 6)
    }

    /// Offered a tall space, the card keeps to its text rather than padding it with nothing.
    @Test @MainActor func anApprovalCardIsNoTallerThanItsText() {
        func height(_ message: String) -> CGFloat {
            let approval = PendingApproval(
                title: "Allow it?", message: message, detail: "", allowLabel: "Allow", denyLabel: "Deny") { _ in }
            let host = NSHostingController(rootView: ApprovalCard(approval: approval) { _ in })
            return host.sizeThatFits(in: NSSize(width: 700, height: 900)).height
        }
        let short = height("One line.")
        #expect(short < 90)
        // Long text still stops at its cap, and scrolls.
        let long = height(Array(repeating: "line", count: 60).joined(separator: "\n"))
        #expect(long > short + 60 && long < short + 130)
    }

    /// The host sends the reason as prose and the command separately, so the card can show
    /// the command verbatim in monospace; older hosts omit `code` and still get a card.
    @Test @MainActor func confirmCarriesTheCommandSeparatelyFromTheReason() throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }
        let client = HostRPCClient()
        let args: [Any] = ["Run command outside sandbox?", "Needs Docker", "Directory: /tmp",
                           "Run once", "Deny", "docker compose up"]
        HostRequests.handle(id: 1, method: "confirm", args: args, kwargs: [:], session: session, client: client)
        let card = try #require(session.pendingApproval)
        #expect(card.message == "Needs Docker")
        #expect(card.code == "docker compose up")
        #expect(card.detail == "Directory: /tmp")
        #expect(card.allowLabel == "Run once")

        HostRequests.handle(id: 2, method: "confirm", args: Array(args.prefix(5)), kwargs: [:],
                                 session: session, client: client)
        #expect(session.pendingApproval?.code == "")
        #expect(session.pendingApproval?.message == "Needs Docker")
    }

    // MARK: Framing

    @Test func helloNamesTheProtocol() throws {
        let line = HostRPCClient.helloLine()
        #expect(line.last == 0x0A)
        let obj = try #require(try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
        #expect(obj["type"] as? String == "hello")
        #expect(obj["protocol"] as? Int == HostRPCClient.protocolVersion)
        // Without it the host puts the command in the message for an older client.
        #expect(obj["confirm_code"] as? Bool == true)
    }

    @Test func composerHelloAsksOnlyForWhatItHandles() throws {
        let line = HostRPCClient.helloLine(notifications: ComposerSession.handledNotifications)
        let obj = try #require(try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
        let listed = try #require(obj["notifications"] as? [String])
        #expect(Set(listed) == ComposerSession.handledNotifications)
        #expect(!listed.contains("turn_event"))
        // A client that handles everything sends no list, which hosts read as "all".
        let all = try #require(try JSONSerialization.jsonObject(with: HostRPCClient.helloLine().dropLast()) as? [String: Any])
        #expect(all["notifications"] == nil)
    }

    @Test func handshakeReadyOrError() {
        #expect(HostRPCClient.handshakeError(["type": "ready", "protocol": 2]) == nil)
        #expect(HostRPCClient.handshakeError(["type": "error", "message": "speaks protocol 3"]) == "speaks protocol 3")
        #expect(HostRPCClient.handshakeError(["type": "welcome"]) != nil)
    }

    @Test func encodesNotifyWithNullTag() throws {
        let data = try #require(HostRPCClient.encode(
            ["type": "notify", "method": "command", "args": ["/compact", NSNull()], "kwargs": [String: Any]()]))
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["method"] as? String == "command")
        let args = try #require(obj["args"] as? [Any])
        #expect(args.first as? String == "/compact")
        #expect(args.last is NSNull)
    }

    @Test func parsesNotifyRequestAndReply() throws {
        guard case .notify(let method, let args, _)? = HostRPCClient.parse(try wire(
            #"{"type":"notify","method":"state","args":[{"busy":true}],"kwargs":{}}"#))
        else { Issue.record("not a notify"); return }
        #expect(method == "state")
        #expect((args.first as? [String: Any])?["busy"] as? Bool == true)

        guard case .request(let id, let name, let reqArgs, let kwargs)? = HostRPCClient.parse(try wire(
            #"{"type":"request","id":7,"method":"run_command","args":["/help"],"kwargs":{"idle":true,"tag":"t1"}}"#))
        else { Issue.record("not a request"); return }
        #expect(id == 7 && name == "run_command")
        #expect(reqArgs.first as? String == "/help")
        #expect(kwargs["tag"] as? String == "t1")

        guard case .reply(let replyID, let result, let error)? = HostRPCClient.parse(try wire(
            #"{"type":"reply","id":1,"result":null}"#))
        else { Issue.record("not a reply"); return }
        #expect(replyID == 1 && result == nil && error == nil)

        guard case .reply(_, _, let failure)? = HostRPCClient.parse(try wire(
            #"{"type":"reply","id":2,"error":{"type":"PermissionError","message":"no"}}"#))
        else { Issue.record("not a reply"); return }
        #expect(failure == "no")

        #expect(HostRPCClient.parse(try wire(#"{"type":"future"}"#)) == nil)
    }

    @Test func requestOnAClosedClientIsAnswered() async {
        // A sheet holding an old connection must not wait forever on it.
        let client = HostRPCClient()
        client.close()
        let error: String? = await withCheckedContinuation { continuation in
            client.request("peek") { _, error in continuation.resume(returning: error) }
        }
        #expect(error != nil)
    }

    @Test func lineBufferSplitsAcrossReads() {
        var buffer = LineBuffer()
        let firstOK = buffer.append(ArraySlice(Array(#"{"a":1}"#.utf8) + [0x0A] + Array(#"{"b":"#.utf8)))
        let a = buffer.nextObject()
        let none = buffer.nextObject()
        let secondOK = buffer.append(ArraySlice(Array("2}\n\nnot json\n".utf8)))
        let b = buffer.nextObject()
        let end = buffer.nextObject()
        #expect(firstOK && secondOK)
        #expect(a?["a"] as? Int == 1)
        #expect(none == nil)
        #expect(b?["b"] as? Int == 2)
        #expect(end == nil)
    }

    @Test func lineBufferFindsAHugeLineSplitAcrossManyReadsInLinearTime() {
        var buffer = LineBuffer()
        let payload = String(repeating: "x", count: 8 * 1024 * 1024)
        let bytes = Array(#"{"big":""#.utf8) + Array(payload.utf8) + Array("\"}\n{\"n\":2}\n".utf8)
        let started = Date()
        var objects: [[String: Any]] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 64 * 1024, bytes.count)
            let accepted = buffer.append(bytes[offset..<end])
            #expect(accepted)
            while let obj = buffer.nextObject() { objects.append(obj) }
            offset = end
        }
        #expect(objects.count == 2)
        #expect((objects.first?["big"] as? String)?.count == payload.count)
        #expect(objects.last?["n"] as? Int == 2)
        // Rescanning the unfinished line on every read took tens of seconds here.
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func lineBufferKeepsFindingLinesAfterCompacting() {
        var buffer = LineBuffer()
        var seen = 0
        for i in 0..<5000 {
            // Lines split mid-way across appends, enough bytes to trigger compaction.
            let line = Array("{\"i\":\(i),\"pad\":\"\(String(repeating: "p", count: 40))\"}\n".utf8)
            let mid = line.count / 2
            _ = buffer.append(ArraySlice(line[..<mid]))
            while buffer.nextObject() != nil { seen += 1 }
            _ = buffer.append(ArraySlice(line[mid...]))
            while let obj = buffer.nextObject() {
                #expect(obj["i"] as? Int == seen)
                seen += 1
            }
        }
        #expect(seen == 5000)
    }

    // MARK: State

    @Test func foldsActivityAndSessionState() throws {
        var state = HostClientState()
        state.applyActivity(try wire(
            #"{"busy":true,"status":"Running shell · ls…","prompt_state":"running","prompt_kind":"user","job_count":2,"queued_prompts":["a","b"],"queued_modes":["steering","queue"]}"#))
        state.applySession(try wire(
            #"{"model":"claude:opus","effort":"high","context":" · 13.1k/600k","session_id":"s1","session_title":"Fix it","startup_pending":false,"startup_error":"","commands":[]}"#))
        #expect(state.busy && state.jobCount == 2)
        #expect(state.phase == "Running shell")
        #expect(state.pendingCounts == (1, 1))
        #expect(state.context == "13.1k/600k")
        #expect(state.sessionID == "s1" && state.sessionTitle == "Fix it" && state.model == "claude:opus")

        let status = state.composerStatus(sendMode: "queue", sendModeOnce: true)
        #expect(status.busy && status.phase == "Running shell")
        #expect(status.steeringPending == 1 && status.queued == 1 && status.jobs == 2)
        #expect(status.sendMode == "queue" && status.sendModeOnce)

        state.applyActivity(["busy": false, "prompt_state": "done", "status": ""])
        #expect(state.phase == "")
        #expect(state.pendingCounts == (0, 0))
    }

    @Test func idleStripNamesTheSessionOrTipsANewOne() throws {
        var state = HostClientState()
        #expect(state.stripIdle == .empty)

        // A new session: the tips the host sent, until it has a name or a finished turn.
        state.applySession(try wire(#"{"session_title":"","tips":["Run `/mcp` to connect","Ask me"]}"#))
        #expect(state.stripIdle == .tips(["Run `/mcp` to connect", "Ask me"]))
        // A turn that leaves no outcome (the local preview) ends them too.
        state.applyActivity(["prompt_state": "done"])
        #expect(state.stripIdle == .empty)
        state.applyActivity(["turn_outcome": "failed"])
        #expect(state.stripIdle == .title(outcome: .failed, name: ""))
        #expect(StripIdle.Outcome.failed.label == "Turn failed")

        // The name is one line, and leads with how the last turn ended when that is known.
        state.applySession(try wire(#"{"session_title":"Fix\n the  login test","tips":[]}"#))
        state.applyActivity(["turn_outcome": "done"])
        #expect(state.stripIdle == .title(outcome: .done, name: "Fix the login test"))
        state.applyActivity(["turn_outcome": ""])
        #expect(state.stripIdle == .title(outcome: nil, name: "Fix the login test"))

        // A host from before tips sends none.
        state = HostClientState()
        state.applySession(try wire(#"{"session_title":""}"#))
        #expect(state.stripIdle == .empty)
    }

    @Test func tipsSetTheirCommandsApart() {
        let parts = StripIdle.tipParts("Run `/extensions on conductor` to let me steer `Tab`")
        #expect(parts.map(\.text) == ["Run ", "/extensions on conductor", " to let me steer ", "Tab"])
        #expect(parts.map(\.isCode) == [false, true, false, true])
        #expect(StripIdle.tipParts("`/btw` asks").map(\.isCode) == [true, false])
    }

    @Test func phaseFollowsTheTerminalWording() {
        var state = HostClientState()
        state.promptState = "running"
        #expect(state.phase == "Thinking")
        state.status = "Waiting for model…"
        #expect(state.phase == "Waiting for model")
        state.promptKind = "command"
        state.prompt = "/compact"
        #expect(state.phase == "/compact")
        state.startupPending = true
        state.busy = true
        #expect(state.phase == "Starting")
    }

    @Test func liveAgentsReplaceOnlyGenericTurnPhases() {
        var state = HostClientState()
        state.promptState = "running"
        state.status = "Waiting for model…"
        #expect(state.activityPhase(activeAgents: 0, needsApproval: false) == "Waiting for model")
        #expect(state.activityPhase(activeAgents: 1, needsApproval: false) == "Working with 1 agent")
        #expect(state.activityPhase(activeAgents: 2, needsApproval: false) == "Working with 2 agents")
        #expect(state.activityPhase(activeAgents: 2, needsApproval: true) == "Waiting for approval")
        state.status = "Waiting for 2 sub-agents…"
        #expect(state.activityPhase(activeAgents: 2, needsApproval: false) == "Working with 2 agents")
        for label in ["Retrying", "Session host failed", "Waiting for trust", "Reading", "Responding"] {
            state.status = label
            #expect(state.activityPhase(activeAgents: 2, needsApproval: false) == label)
        }
        state.promptKind = "command"
        state.prompt = "/compact"
        #expect(state.activityPhase(activeAgents: 2, needsApproval: true) == "/compact")
    }

    @Test @MainActor func planMeterRespectsReduceMotion() {
        #expect(PlanProgressBar.animation(reduceMotion: true) == nil)
        #expect(PlanProgressBar.animation(reduceMotion: false) != nil)
    }

    @Test func startingIsInvisibleUntilAMessageWaitsOnIt() {
        var state = HostClientState()
        state.startupPending = true
        var status = state.composerStatus(sendMode: "queue", sendModeOnce: false)
        #expect(!status.busy && !status.starting && status.phase == "")

        // The host holds the first message as queued while it starts: it is about to
        // run, so only the one after it counts as in line.
        state.busy = true
        state.queuedPrompts = ["first", "second"]
        state.queuedModes = ["queue", "queue"]
        status = state.composerStatus(sendMode: "queue", sendModeOnce: false)
        #expect(status.busy && status.starting && status.phase == "Starting")
        #expect(status.queued == 1)

        // Steering is the default mode: the first message is no "1 steering" either.
        state.queuedPrompts = ["first"]
        state.queuedModes = ["steering"]
        #expect(state.pendingCounts == (0, 0))
        state.queuedPrompts = ["first", "second"]
        state.queuedModes = ["steering", "queue"]
        #expect(state.pendingCounts == (0, 1))
    }

    @Test func backgroundMCPDefaultEnableStaysCalmUntilAPromptWaits() {
        var state = HostClientState()
        state.busy = true
        state.status = "Enabling default MCP servers…"
        state.mcp = MCPState(busy: true, enablingDefaults: true, status: "Enabling default MCP servers…")

        // Idle pane opening or returning to a session: no turn spinner flash or blank-pane exit.
        #expect(state.isOnlyEnablingMCPDefaults)
        #expect(!state.hasActiveWork)
        var status = state.composerStatus(sendMode: "steering", sendModeOnce: false)
        #expect(!status.busy && status.phase == "")

        // Even before `session_state["mcp"]` arrives, the status string alone keeps it calm.
        var earlyState = HostClientState()
        earlyState.busy = true
        earlyState.status = "Enabling default MCP servers…"
        #expect(earlyState.isOnlyEnablingMCPDefaults)
        #expect(!earlyState.hasActiveWork)

        // A prompt queued behind default MCP startup surfaces the wait phase,
        // without double-counting the opening prompt as a "1 steering" badge.
        state.queuedPrompts = ["hello"]
        state.queuedModes = ["steering"]
        #expect(!state.isOnlyEnablingMCPDefaults)
        #expect(state.hasActiveTurn)
        status = state.composerStatus(sendMode: "steering", sendModeOnce: false)
        #expect(status.busy && status.phase == "Enabling default MCP servers")
        #expect(status.steeringPending == 0 && status.queued == 0)

        // Interactive enable (non-default) surfaces its status on the composer strip
        // while keeping hasActiveTurn false so blank-pane and unread stay calm.
        state.queuedPrompts = []
        state.queuedModes = []
        state.status = "Enabling MCP 'datadog' — complete browser sign-in if prompted…"
        state.mcp = MCPState(
            busy: true,
            enablingDefaults: false,
            status: "Enabling MCP 'datadog' — complete browser sign-in if prompted…")
        #expect(!state.isOnlyEnablingMCPDefaults)
        #expect(state.isOnlyMCPWork)
        #expect(state.hasActiveWork)
        #expect(!state.hasActiveTurn)
        status = state.composerStatus(sendMode: "steering", sendModeOnce: false)
        #expect(status.busy && status.phase == "Enabling MCP 'datadog' — complete browser sign-in if prompted")
    }

    @Test func pendingBubblesSkipMessagesAStandInAlreadyShows() {
        let pending = [
            PendingPrompt(id: "q:a#0", text: "a", mode: .queued),
            PendingPrompt(id: "q:b#0", text: "b", mode: .queued),
        ]
        var shown = LocalPrompt(id: "local-1", text: "a")
        // Not yet sent: the host cannot be holding it.
        #expect(LiveTranscriptController.pending(pending, shownAs: [shown]).map(\.text) == ["a", "b"])
        shown.sent = true
        #expect(LiveTranscriptController.pending(pending, shownAs: [shown]).map(\.text) == ["b"])
    }

    @Test func countsSideQuestions() {
        var state = HostClientState()
        state.applyAsides([
            "1": ["status": "running", "read": false],
            "2": ["status": "done", "read": false],
            "3": ["status": "done", "read": true],
        ])
        #expect(state.asidesRunning == 1 && state.asidesReady == 1)
    }

    @Test func decodesPlanItems() {
        let plan = PlanItem.decode([
            ["id": "a1", "content": "Add it", "status": "in_progress", "active_form": "Adding it", "size": "L"],
            ["id": "b2", "content": "Test it"],
        ])
        #expect(plan == [
            PlanItem(id: "a1", content: "Add it", status: "in_progress", activeForm: "Adding it", size: "L"),
            PlanItem(id: "b2", content: "Test it", status: "pending", activeForm: "", size: nil),
        ])
        #expect(PlanItem.decode(nil).isEmpty)
    }

    // MARK: Spawning

    @Test func parsesSpawnOutput() {
        let out = "Last login: today\n{\"id\": \"ab12cd34\", \"socket\": \"/h/ab12cd34.sock\", \"log\": \"/h/ab12cd34.log\", \"pid\": 42, \"existing\": false}\n"
        #expect(ComposerSession.parseSpawnOutput(out)
            == .host(id: "ab12cd34", socket: "/h/ab12cd34.sock", log: "/h/ab12cd34.log", pid: 42, existing: false))
        #expect(ComposerSession.parseSpawnOutput(#"{"trust": {"key": "/r", "code": [".pcode/worktree-setup"]}}"#)
            == .trust(key: "/r", code: [".pcode/worktree-setup"]))
        #expect(ComposerSession.parseSpawnOutput(#"{"error": "Workspace /x is not an existing directory."}"#)
            == .error("Workspace /x is not an existing directory."))
        #expect(ComposerSession.parseSpawnOutput(#"{"error": "Gone.", "missing_project": "/x"}"#)
            == .missingProject("/x", message: "Gone."))
        #expect(ComposerSession.parseSpawnOutput("", stderr: "pcode: command not found\n", status: 127)
            == .error("pcode: command not found"))
    }

    @Test func spawnArguments() {
        #expect(ComposerSession.spawnArguments(resume: nil, trust: nil) == ["--host", "--spawn-only"])
        #expect(ComposerSession.spawnArguments(resume: "s1", trust: nil, recreateProject: true)
            == ["--host", "--spawn-only", "--recreate-project", "-c", "s1"])
        #expect(ComposerSession.spawnArguments(resume: "s1", trust: "trust")
            == ["--host", "--spawn-only=trust", "-c", "s1"])
    }

    @Test func checkoutOverrideOnlyAppliesToFreshHosts() {
        let base = ["--host", "--spawn-only"]
        #expect(ComposerSession.spawnArguments(resume: nil, trust: nil, worktreeChoice: .new)
            == base + ["--worktree"])
        #expect(ComposerSession.spawnArguments(resume: nil, trust: "trust", worktreeChoice: .main)
            == ["--host", "--spawn-only=trust", "--no-worktree"])
        #expect(ComposerSession.spawnArguments(resume: "s1", trust: nil, worktreeChoice: .new)
            == base + ["-c", "s1"])
        #expect(ComposerSession.spawnArguments(resume: nil, trust: nil, taskID: "t", worktreeChoice: .main)
            == base + ["--task", "t"])
        #expect(ComposerSession.spawnArguments(resume: nil, trust: nil, isConductor: true, worktreeChoice: .new)
            == base + ["--conductor"])
    }

    @Test @MainActor func onlyBlankMainCheckoutSessionsCanChangeWorktree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        try "gitdir: ../.git/worktrees/linked".write(to: linked.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let session = ComposerSession(directory: root.path, resumeSessionID: nil, launchHostID: "deadbeef")
        let existing = ComposerSession(directory: root.path, resumeSessionID: nil, launchHostID: "deadbeef",
                                            existingHostID: "deadbeef")
        let other = ComposerSession(directory: linked.path, resumeSessionID: nil, launchHostID: "deadbeef")
        defer { session.stop(); existing.stop(); other.stop() }
        #expect(!existing.canChooseWorktree)
        #expect(!other.canChooseWorktree)
        #expect(session.canChooseWorktree)
        #expect(session.worktreeChoice == .automatic)
        #expect(session.isOpenToWorktree && !other.isOpenToWorktree)
        session.worktreeChoice = .new
        #expect(session.canChooseWorktree)
        #expect(!session.isOpenToWorktree)
        session.worktreeChoice = .automatic
        session.declinedWorktree = true
        #expect(!session.isOpenToWorktree)
        #expect(session.worktreeChoice == .automatic)
        session.worktreeChoice = .new
        #expect(session.submitPrompt("first prompt"))
        #expect(!session.canChooseWorktree)
        session.worktreeChoice = .main
        #expect(session.worktreeChoice == .new)
    }

    @Test @MainActor func draftOffersWorktreesOnlyOnceThereIsACommit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ProjectRepository.inspect(root.path) == .notGit)
        _ = ForkWorkspaceProbe.runGit(["init", "-q"], in: root.path)
        #expect(ProjectRepository.inspect(root.path) == .noCommits(isEmpty: true))
        try "x".write(to: root.appendingPathComponent("a"), atomically: true, encoding: .utf8)
        #expect(ProjectRepository.inspect(root.path) == .noCommits(isEmpty: false))
        _ = ForkWorkspaceProbe.runGit(
            ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "x"],
            in: root.path)
        #expect(ProjectRepository.inspect(root.path) == .ready)

        let session = ComposerSession(directory: root.path, resumeSessionID: nil, launchHostID: "deadbeef")
        defer { session.stop() }
        session.worktreeChoice = .new
        session.repositoryFound(.noCommits(isEmpty: true))
        #expect(session.worktreeChoice == .automatic)
        #expect(session.repository == .noCommits(isEmpty: true))
    }

    @Test @MainActor func failedHostShowsNoRunningTurn() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil, launchHostID: "deadbeef")
        defer { session.stop() }
        #expect(session.submitPrompt("queued"))
        #expect(session.isTurnRunning)
        session.failForTesting("gone")
        #expect(session.isBusy)
        #expect(!session.isTurnRunning)
    }

    /// Reopen after pcode removed the pane's session worktree: spawn from somewhere that exists.
    @Test func spawnDirectoryFallsBackWhenWorktreeIsGone() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("spawn-dir-\(UUID().uuidString)").path
        let project = root + "/project"
        let worktree = project + "/.worktrees/pcode-abc"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        #expect(ComposerSession.spawnDirectory(worktree, projectPath: project) == worktree)
        try FileManager.default.removeItem(atPath: worktree)
        #expect(ComposerSession.spawnDirectory(worktree, projectPath: project) == project)
        #expect(ComposerSession.spawnDirectory(worktree, projectPath: nil) == project + "/.worktrees")
        #expect(ComposerSession.spawnDirectory(worktree, projectPath: root + "/gone")
            == project + "/.worktrees")
    }

    @Test func taskBoardFlag() {
        #expect(!TaskBoardVisibility.enabled(preferences: [:]))  // Off until the extension is added.
        #expect(!TaskBoardVisibility.enabled(preferences: ["task_board": "off"]))
        #expect(TaskBoardVisibility.enabled(preferences: ["task_board": "on"]))
        // The retired `experimental` gate no longer affects the board.
        #expect(!TaskBoardVisibility.enabled(preferences: ["experimental": "on"]))
    }

    @Test func preferencesPathFollowsPcode() {
        #expect(Preferences.url(environment: ["PCODE_CONFIG_DIR": "/c"]).path == "/c/preferences.json")
        #expect(Preferences.url(environment: ["XDG_CONFIG_HOME": "/x"]).path == "/x/pcode/preferences.json")
    }

    // MARK: Sending

    @Test func shellAndTerminalCommands() {
        #expect(ComposerSession.isShellCommand("!ls -la"))
        #expect(!ComposerSession.isShellCommand("!"))
        #expect(!ComposerSession.isShellCommand("!!"))
        #expect(!ComposerSession.isShellCommand("hi !there"))
        let catalog = CommandCatalog()
        #expect(catalog.handling(for: "/help") == .native)
        #expect(catalog.handling(for: "/switch") == .native)
        #expect(catalog.handling(for: "/paste-image") == .terminal)
        #expect(catalog.handling(for: "/new write the docs") == .native)
        #expect(catalog.handling(for: "/new") == .session)
        #expect(catalog.handling(for: "/compact") == .session)
    }

    @Test @MainActor func commandAccentOnlyRendersOnTheLeadingToken() throws {
        let editor = ComposerEditorView()
        let view = editor.textView
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let cat = catalog()
        func edit(_ text: String) {
            view.string = text
            editor.updateCommandColor(for: .classify(text, catalog: cat))
        }
        func accented(_ color: NSColor) -> [NSRange] {
            layout.ensureLayout(for: layout.documentRange)
            var ranges: [NSRange] = []
            layout.enumerateRenderingAttributes(from: layout.documentRange.location, reverse: false) { _, attributes, range in
                if attributes[.foregroundColor] as? NSColor == color {
                    ranges.append(NSRange(location: content.offset(from: layout.documentRange.location, to: range.location),
                                          length: content.offset(from: range.location, to: range.endLocation)))
                }
                return true
            }
            return ranges
        }
        func mark() -> (NSRange, ComposerTextView.CommandMarkStyle)? {
            view.commandMark.map { mark in
                (NSRange(location: content.offset(from: layout.documentRange.location, to: mark.range.location),
                         length: content.offset(from: mark.range.location, to: mark.range.endLocation)), mark.style)
            }
        }
        edit("  /help 🐈 /other")
        editor.applyColors(foreground: .black, accent: .blue)
        #expect(accented(.blue) == [NSRange(location: 2, length: 5)])
        #expect(mark()?.0 == NSRange(location: 2, length: 5))
        #expect(mark()?.1 == .chip)
        #expect(view.typingAttributes[.foregroundColor] as? NSColor == .black)
        editor.applyColors(foreground: .black, accent: .purple)
        #expect(accented(.purple) == [NSRange(location: 2, length: 5)])
        edit("/model\nnext")
        #expect(accented(.purple) == [NSRange(location: 0, length: 6)])
        edit("/tmp/file")
        #expect(accented(.purple).isEmpty)
        #expect(mark() == nil)
        // Unknown: no accent or chip, a dotted underline instead.
        edit("/wrong thing")
        #expect(accented(.purple).isEmpty)
        #expect(mark()?.0 == NSRange(location: 0, length: 6))
        #expect(mark()?.1 == .dottedUnderline)
        // Still typing a known prefix: a dimmer accent, no chip or underline.
        edit("/mod")
        #expect(accented(.purple).isEmpty)
        #expect(mark() == nil)
        edit("plain")
        #expect(mark() == nil)
    }

    @Test func draftModeClassifiesNormalShellAndCommand() {
        let cat = catalog()
        #expect(ComposerDraftMode.classify("", catalog: cat) == .normal)
        #expect(ComposerDraftMode.classify("   ", catalog: cat) == .normal)
        #expect(ComposerDraftMode.classify("fix the composer", catalog: cat) == .normal)
        #expect(ComposerDraftMode.classify("!ls -la", catalog: cat) == .shell)
        #expect(ComposerDraftMode.classify("!", catalog: cat) == .normal)
        #expect(ComposerDraftMode.classify("!!", catalog: cat) == .normal)
        #expect(ComposerDraftMode.classify("/compact", catalog: cat) == .command)
        #expect(ComposerDraftMode.classify("/model claude", catalog: cat) == .command)
        #expect(ComposerDraftMode.classify("/commands", catalog: cat) == .command)  // An alias.
        #expect(ComposerDraftMode.classify("/paste-image", catalog: cat) == .command)  // Router-answered.
        #expect(ComposerDraftMode.classify("/tmp/shot.png what is this?", catalog: cat) == .normal)
        #expect(ComposerDraftMode.classify("/", catalog: cat) == .partialCommand)
        #expect(ComposerDraftMode.classify("/comp", catalog: cat) == .partialCommand)
        #expect(ComposerDraftMode.classify("/them", catalog: cat) == .partialCommand)  // On the way to /theme.
        #expect(ComposerDraftMode.classify("/comp ", catalog: cat) == .unknownCommand)
        #expect(ComposerDraftMode.classify("/wrong", catalog: cat) == .unknownCommand)
        #expect(ComposerDraftMode.classify("/wrong do it", catalog: cat) == .unknownCommand)
        // Before the host's catalog arrives, an unknown name may be a session command.
        #expect(ComposerDraftMode.classify("/compact", catalog: CommandCatalog()) == .partialCommand)
    }

    /// A recognized command shows no badge, so typing `/btw` never opens the strip for one.
    @Test func onlyShellAndUnknownCommandsShowABadge() {
        #expect(ComposerDraftMode.shell.showsBadge)
        #expect(ComposerDraftMode.unknownCommand.showsBadge)
        for mode in [ComposerDraftMode.normal, .command, .partialCommand] {
            #expect(!mode.showsBadge)
        }
    }

    // MARK: Completion menu

    private func catalog() -> CommandCatalog {
        CommandCatalog(snapshot: .init(
            commands: [
                SlashCommand("/compact", "Summarize the conversation"),
                SlashCommand("/model", "Switch model", arguments: ["claude:opus", "openai:gpt"]),
            ],
            models: ["claude:opus"]))
    }

    @Test func commandRowsReplaceTheTypedWord() {
        let rows = ComposerCompletion.commandRows(catalog(), text: "/com", caret: 4)
        #expect(rows.map(\.insertion).contains("/compact"))
        #expect(rows.map(\.insertion).contains("/commands") == false)  // An alias completes as its name.
        let compact = rows.first { $0.insertion == "/compact" }!
        #expect(compact.range == NSRange(location: 0, length: 4))
        #expect(compact.meta == "Summarize the conversation")
        #expect(ComposerCompletion.apply(compact, to: "/com") == ("/compact", 8))
    }

    @Test func commandRowsCompleteArguments() {
        let rows = ComposerCompletion.commandRows(catalog(), text: "/model cl", caret: 9)
        #expect(rows.map(\.insertion) == ["claude:opus"])
        #expect(rows[0].range == NSRange(location: 7, length: 2))
        #expect(ComposerCompletion.apply(rows[0], to: "/model cl").text == "/model claude:opus")
    }

    @Test func noRowsForProseOrTextAfterTheCaret() {
        #expect(ComposerCompletion.commandRows(catalog(), text: "hello", caret: 5).isEmpty)
        #expect(ComposerCompletion.commandRows(catalog(), text: "/com x", caret: 4).isEmpty)
        #expect(ComposerCompletion.commandRows(catalog(), text: "/com", caret: 99).isEmpty)
    }

    @Test func menuSelectionFollowsTheTerminal() {
        let menu = ComposerCompletion(catalog: catalog(), files: nil)
        menu.update(text: "/", caret: 1)
        #expect(menu.isOpen && menu.selected == nil)
        // Nothing selected: Enter sends, Tab takes the first row.
        #expect(menu.chosen == nil)
        #expect(menu.offered == menu.rows.first)
        menu.move(1)
        #expect(menu.selected == 0 && menu.chosen == menu.rows[0])
        menu.move(-1)
        #expect(menu.selected == menu.rows.count - 1)  // Wraps.
        // Escape closes it until the text changes.
        menu.dismiss()
        #expect(!menu.isOpen)
        menu.update(text: "/", caret: 1)
        #expect(!menu.isOpen)
        menu.update(text: "/c", caret: 2)
        #expect(menu.isOpen && menu.selected == nil)
    }

    @Test @MainActor func returnChoosesTheHighlightedFileUnlessDismissed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for path in ["alpha.txt", "beta.txt"] { try Data().write(to: dir.appendingPathComponent(path)) }
        let index = FileIndex(root: dir)
        index.refreshNow()
        let menu = ComposerCompletion(catalog: catalog(), files: index)
        let view = NSTextView(frame: .zero)
        view.string = "see @"
        menu.update(text: view.string, caret: 5)
        let deadline = Date().addingTimeInterval(5)
        while menu.rows.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(menu.rows.count == 2)
        #expect(menu.selected == 0 && menu.chosen == menu.rows.first)
        menu.move(1)
        #expect(menu.selected == 1)
        menu.move(1)
        #expect(menu.selected == 0)
        menu.move(-1)
        let expected = menu.rows[1].insertion
        #expect(menu.handleReturn(in: view))
        #expect(view.string == "see " + expected)
        #expect(!menu.handleReturn(in: view))

        // Return before the next ranking lands must not take the old range or send.
        view.string = "@a"
        menu.update(text: view.string, caret: 2)
        menu.move(1)
        view.string = "@alpha"
        menu.update(text: view.string, caret: 6)
        #expect(menu.handleReturn(in: view))
        #expect(view.string == "./alpha.txt ")

        view.string = "@unknown"
        menu.update(text: view.string, caret: 8)
        #expect(menu.handleReturn(in: view))
        #expect(view.string == "@unknown")
        #expect(!menu.handleReturn(in: view))

        view.string = "@a"
        menu.update(text: view.string, caret: 2)
        #expect(menu.isOpen)
        menu.dismiss()
        menu.update(text: view.string, caret: 2)
        #expect(!menu.handleReturn(in: view))
        #expect(view.string == "@a")
    }

    @Test @MainActor func emptyFirstListingReleasesCompletionKeys() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = FileIndex(root: dir)
        let menu = ComposerCompletion(catalog: catalog(), files: index)
        menu.update(text: "@", caret: 1)
        let deadline = Date().addingTimeInterval(5)
        while menu.isOpen, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(index.isLoaded)
        #expect(!menu.isOpen)
        #expect(!menu.handleReturn(in: NSTextView(frame: .zero)))
    }

    @Test func fileTokenNeedsAnIndex() {
        let menu = ComposerCompletion(catalog: catalog(), files: nil)
        menu.update(text: "look at @ui", caret: 11)
        #expect(!menu.isOpen)
    }

    @Test func filePickerListDecodesAsAPickList() throws {
        let list = ComposerSession.filePickerList(["src/a.py", "docs/b c.md", "README.md"], loaded: true)
        let data = try JSONSerialization.data(withJSONObject: list)
        let payload = try JSONDecoder().decode(TerminalPicker.Payload.self, from: data)
        #expect(payload.items.map(\.id) == ["src/a.py", "docs/b c.md", "README.md"])
        #expect(payload.items[2].search == ["readme.md", "readme.md"])
        #expect(payload.items[0].search == ["a.py", "src/a.py"])
        #expect(payload.match == "fuzzy")
        #expect(FileIndex.Item(path: "docs/b c.md").insertion == "\"./docs/b c.md\" ")
    }

    @Test func localPickerHandsThePickBack() {
        let picker = TerminalPicker()
        var picked: String?
        var closed = false
        picker.onClosed = { closed = true }
        picker.showLocal(ComposerSession.filePickerList(["src/a.py", "src/b.py"], loaded: true)) { id, _ in
            picked = id
        }
        #expect(picker.rows.count == 2)
        picker.query = "B.PY"  // Case does not matter, as in pcode's pickers.
        picker.accept()
        #expect(picked == "src/b.py" && closed)
    }

    @Test func menuKeysOnlyWhileOpen() {
        let open = { (code: UInt16, chars: String?, mods: NSEvent.ModifierFlags) in
            ComposerTextView.action(keyCode: code, characters: chars, modifiers: mods,
                                         onFirstLine: true, onLastLine: true, menuOpen: true)
        }
        #expect(open(48, "\t", []) == .menuAccept)
        #expect(open(37, "l", .control) == .menuAccept)
        #expect(open(126, nil, []) == .menuPrevious)
        #expect(open(35, "p", .control) == .menuPrevious)
        #expect(open(125, nil, []) == .menuNext)
        #expect(open(45, "n", .control) == .menuNext)
        #expect(open(53, "\u{1b}", []) == .menuClose)
        #expect(open(36, "\r", []) == .submit)  // The session decides: take a selection or send.
        #expect(action(126, nil, first: true) == .historyPrevious)  // Closed: history again.
        #expect(action(48, "\t") == .complete)  // Closed: Tab opens completion, never types a tab.
        #expect(action(0, "a", [.command, .shift]) == .openFilePicker)
    }

    // MARK: History and drafts

    @Test func historyKeepsTheTextInProgressAndSavesDrafts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("composer-drafts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = PromptHistory(entries: ["first", "second"], drafts: DraftStore(directory: dir))
        #expect(history.up(current: "typing") == "second")
        #expect(history.up(current: "second") == "first")
        #expect(history.down(current: "first") == "second")
        #expect(history.down(current: "second") == "typing")
        history.saveDrafts(current: "typing")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".txt") }
        #expect(files.count == 1)
        #expect(try String(contentsOf: dir.appendingPathComponent(files[0]), encoding: .utf8) == "typing")
        history.send("typing")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".txt") }.isEmpty)
    }

    @Test func echoedPromptsReplaceLocalRows() {
        #expect(LiveTranscriptController.echoedPrompt(.turnStarted(prompt: "hi", isSide: false, runID: "")) == "hi")
        #expect(LiveTranscriptController.echoedPrompt(.turnStarted(prompt: "hi", isSide: false, runID: "", continuation: .checkpoint)) == nil)
        #expect(LiveTranscriptController.echoedPrompt(.turnStarted(prompt: "q", isSide: true, runID: "")) == nil)
        #expect(LiveTranscriptController.echoedPrompt(.user(text: "!ls")) == "!ls")
        #expect(LiveTranscriptController.echoedPrompt(.note("x")) == nil)
    }

    // MARK: Keys (`pcode.prompt_keys`)

    private func action(_ keyCode: UInt16, _ chars: String?, _ mods: NSEvent.ModifierFlags = [],
                        first: Bool = false, last: Bool = false) -> ComposerTextView.Action? {
        ComposerTextView.action(keyCode: keyCode, characters: chars, modifiers: mods, onFirstLine: first, onLastLine: last)
    }

    @Test func keysMatchTheTerminalEditor() {
        #expect(action(36, "\r") == .submit)
        #expect(action(76, "\r") == .submit)
        #expect(action(36, "\r", .shift) == .newline)
        #expect(action(36, "\r", .option) == .newline)
        #expect(action(36, "\r", .control) == .interruptSubmit)
        #expect(action(38, "j", .control) == .newline)
        #expect(action(8, "c", .control) == .clearOrCancel)
        #expect(action(1, "s", .control) == .cycleSendMode)
        #expect(action(8, "c", .command) == nil)  // Cmd+C copies.
        #expect(action(0, "a", .control) == nil)  // Emacs keys stay NSTextView's.
        #expect(action(126, nil, first: true) == .historyPrevious)
        #expect(action(126, nil, first: false) == nil)
        #expect(action(125, nil, last: true) == .historyNext)
    }

    // MARK: Review fixes

    @Test func echoesAnswerTheOldestSentStandInWithTheirText() {
        let prompts = [
            LocalPrompt(id: "a", text: "again", sent: true),
            LocalPrompt(id: "b", text: "next", sent: true),
            LocalPrompt(id: "c", text: "again", sent: true),
        ]
        #expect(LiveTranscriptController.echoAnswers("again", prompts) == 0)
        // A steering message the host let pass a queued one is echoed out of order.
        #expect(LiveTranscriptController.echoAnswers("next", prompts) == 1)
        #expect(LiveTranscriptController.echoAnswers("other", prompts) == nil)
        let unsent = [LocalPrompt(id: "a", text: "again", sent: false)]
        #expect(LiveTranscriptController.echoAnswers("again", unsent) == nil)
    }

    @Test func historyOnlyAccountsForTrailingSentStandIns() {
        let history: [HostEvent] = [
            .turnStarted(prompt: "again", isSide: false, runID: ""),
            .message(markdown: "ok"),
        ]
        // An older prompt with the same text does not take an unsent stand-in...
        #expect(LiveTranscriptController.promptsAlreadyRun(
            history: history, prompts: [LocalPrompt(id: "a", text: "again", sent: false)]) == 0)
        // ...but a sent one the host ran before this observer connected is accounted for.
        #expect(LiveTranscriptController.promptsAlreadyRun(
            history: history, prompts: [LocalPrompt(id: "a", text: "again", sent: true),
                                        LocalPrompt(id: "b", text: "more", sent: true)]) == 1)
        #expect(LiveTranscriptController.promptsAlreadyRun(
            history: history + [.user(text: "more")],
            prompts: [LocalPrompt(id: "a", text: "again", sent: true),
                      LocalPrompt(id: "b", text: "more", sent: true)]) == 2)
    }

    @Test func spawnAnswerIsACompleteLine() {
        #expect(!ComposerSession.isAnswer(Data("Last login\n".utf8)))
        #expect(!ComposerSession.isAnswer(Data(#"{"id": "ab12cd34""#.utf8)))  // Half a line.
        #expect(ComposerSession.isAnswer(Data("motd\n{\"id\": \"ab12cd34\", \"socket\": \"/s\"}\n".utf8)))
        #expect(ComposerSession.isAnswer(Data(#"{"error": "no"}"#.utf8 + [0x0A])))
        #expect(ComposerSession.isAnswer(Data(#"{"trust": {}}"#.utf8 + [0x0A])))
    }

    @Test func spawnedChildRunsInItsOwnGroupAndAnswers() throws {
        let err = FileManager.default.temporaryDirectory.appendingPathComponent("spawn-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: err) }
        let child = try #require(SpawnedChild(
            argv: ["/bin/sh", "-c", "echo '{\"id\": \"x\"}'; echo oops >&2; (sleep 30 &)"],
            environment: ["PATH": "/usr/bin:/bin"], directory: "/tmp", stderrPath: err.path))
        defer { kill(-child.pid, SIGKILL); child.closePipe() }
        #expect(getpgid(child.pid) == child.pid)
        var bytes = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        let deadline = Date().addingTimeInterval(5)
        while !ComposerSession.isAnswer(bytes), Date() < deadline {
            let n = read(child.stdout, &chunk, chunk.count)
            if n <= 0 { break }
            bytes.append(contentsOf: chunk[0..<n])
        }
        #expect(ComposerSession.isAnswer(bytes))
    }

    @Test func savedHostPanesReopenOnlyLiveUnopenedHosts() {
        let saved = [
            Workspace.SavedHostPane(hostID: "aaaa0001", directory: "/w", projectPath: "/w"),
            Workspace.SavedHostPane(hostID: "aaaa0002", directory: "/w", projectPath: "/w"),
            Workspace.SavedHostPane(hostID: "aaaa0003", directory: "/w", projectPath: "/w"),
        ]
        let live: [(id: String, pid: Int32, sessionID: String)] = [
            ("aaaa0001", 10, ""), ("aaaa0003", 12, "s3"),
        ]
        let reopen = Workspace.reopenableHostPanes(saved, live: live, openSessions: [])
        #expect(reopen.map(\.pane.hostID) == ["aaaa0001", "aaaa0003"])
        #expect(reopen.map(\.sessionID) == [nil, "s3"])
        #expect(Workspace.reopenableHostPanes(saved, live: live, openSessions: ["s3"])
            .map(\.pane.hostID) == ["aaaa0001"])
    }

    @Test func unencodableReplyIsAnError() {
        #expect(HostRPCClient.encode(["type": "reply", "id": 1, "result": Date()]) == nil)
    }

    // MARK: Owner decisions (B)

    @Test func aLeadingPathIsAPromptNotACommand() {
        let catalog = CommandCatalog(snapshot: .init(commands: [SlashCommand("/compact", "")]))
        #expect(ComposerSession.isPathPrompt("/tmp/shot.png what is this", catalog: catalog))
        #expect(ComposerSession.isPathPrompt("/Users/me/a b", catalog: catalog))
        #expect(!ComposerSession.isPathPrompt("/compact", catalog: catalog))
        #expect(!ComposerSession.isPathPrompt("/unknown arg/with/slash", catalog: catalog))  // First word has none.
        #expect(!ComposerSession.isPathPrompt("hello /tmp/x", catalog: catalog))
    }

    @Test func tabReopensADismissedMenu() {
        let menu = ComposerCompletion(catalog: catalog(), files: nil)
        menu.update(text: "/", caret: 1)
        menu.dismiss()
        #expect(!menu.isOpen)
        menu.reopen(text: "/", caret: 1)
        #expect(menu.isOpen)
    }

    @Test func fileIndexRefreshesWhenOlderThanAsked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("composer-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = FileIndex(root: dir, cacheSeconds: 600)
        index.refreshNow()
        try Data().write(to: dir.appendingPathComponent("new.txt"))
        index.refreshIfStale(now: Date().addingTimeInterval(1))  // Fresh by the 600s cache: nothing.
        index.refreshIfStale(now: Date().addingTimeInterval(3), maxAge: 2)
        let deadline = Date().addingTimeInterval(5)
        while !index.paths.contains("new.txt"), Date() < deadline { usleep(20_000) }
        #expect(index.paths.contains("new.txt"))
    }

    // MARK: Task strip (phase 4)

    private func step(_ id: String, _ status: String, size: String? = nil, parent: String? = nil,
                      active: String = "") -> PlanItem {
        PlanItem(id: id, content: "Do \(id)", status: status, activeForm: active, size: size, parentID: parent)
    }

    @Test func progressWeighsLikeTheTerminal() {
        // plan_sizes.plan_progress: S1 M3 L8, unsized as M, cancelled out, running half.
        let items = [step("a", "completed", size: "S"), step("b", "in_progress", size: "L"),
                     step("c", "pending"), step("d", "cancelled", size: "L")]
        let fraction = PlanProgress.fraction(items)!
        #expect(abs(fraction - (1 + 4) / 12.0) < 1e-9)
        #expect(PlanProgress.fraction([]) == nil)
        #expect(PlanProgress.fraction([step("x", "cancelled")]) == nil)
        #expect(PlanProgress.fraction([step("x", "completed")]) == 1)
    }

    @Test func summaryCountsAndNamesTheStepInFlight() {
        let items = [step("a", "completed"), step("b", "in_progress", active: "Doing b"), step("c", "cancelled")]
        #expect(PlanProgress.count(items) == (1, 3))  // panel_title: completed / all.
        #expect(PlanProgress.current(items) == "Doing b")
        #expect(PlanProgress.current([step("b", "in_progress")]) == "Do b")
        #expect(PlanProgress.current([step("a", "pending")]) == nil)
        #expect(PlanProgress.glyph("completed") == "✔")
        #expect(PlanProgress.glyph("cancelled") == "–")
        #expect(PlanProgress.glyph("in_progress") == "↺")
        #expect(PlanProgress.glyph("pending") == "○")
    }

    @Test func rowsNestByParent() {
        let items = [step("a", "pending"), step("c", "pending", parent: "a"), step("b", "pending"),
                     step("d", "pending", parent: "c"), step("e", "pending", parent: "missing")]
        let rows = PlanProgress.rows(items)
        #expect(rows.map(\.item.id) == ["a", "c", "d", "b", "e"])
        #expect(rows.map(\.depth) == [0, 1, 2, 0, 0])
        // A parent cycle still lists every step once.
        let cycle = [step("x", "pending", parent: "y"), step("y", "pending", parent: "x")]
        #expect(Set(PlanProgress.rows(cycle).map(\.item.id)) == ["x", "y"])
        #expect(PlanProgress.rows(cycle).count == 2)
    }

    @Test func planDecodesParentsAndDependencies() {
        let plan = PlanItem.decode([["id": "b", "content": "B", "status": "pending",
                                          "parent_id": "a", "depends_on": ["a"], "size": NSNull()]])
        #expect(plan.first?.parentID == "a")
        #expect(plan.first?.dependsOn == ["a"])
        #expect(plan.first?.size == nil)
    }

    @Test func planKeyIsCmdShiftK() {
        #expect(action(40, "k", [.command, .shift]) == .showPlan)
        #expect(action(53, "\u{1b}") == .escape)
    }

    // MARK: Plan in the Session Inspector's Activity tab

    @Test func planSectionShowsOnlyWithAPlan() {
        #expect(!PlanProgress.isVisible([]))
        #expect(PlanProgress.isVisible([step("a", "pending")]))
        // A finished plan stays: it is still what the session did.
        #expect(PlanProgress.isVisible([step("a", "completed")]))
    }

    @Test func planHeadlineIsTheStepInFlightOrThatItIsDone() {
        let running = [step("a", "completed"), step("b", "in_progress", active: "Doing b"), step("c", "pending")]
        #expect(PlanProgress.headline(running) == "Doing b")
        #expect(PlanProgress.countLabel(running) == "1/3")
        #expect(!PlanProgress.isComplete(running))

        // Between steps there is nothing to name: the count carries it.
        let waiting = [step("a", "completed"), step("b", "pending")]
        #expect(PlanProgress.headline(waiting) == nil)
        #expect(PlanProgress.countLabel(waiting) == "1/2")

        // Cancelled steps don't hold a plan open, but a plan of only cancelled steps isn't "complete".
        let done = [step("a", "completed"), step("b", "cancelled"), step("c", "completed")]
        #expect(PlanProgress.isComplete(done))
        #expect(PlanProgress.headline(done) == "Plan complete")
        #expect(PlanProgress.countLabel(done) == "2/3")
        #expect(!PlanProgress.isComplete([step("a", "cancelled")]))
        #expect(!PlanProgress.isComplete([]))
        #expect(PlanProgress.headline([]) == nil)

        #expect(TaskStripSummary.accessibilityLabel(running) == "Plan, 1 of 3 steps completed, Doing b")
        #expect(TaskStripSummary.accessibilityLabel(waiting) == "Plan, 1 of 2 steps completed")
        #expect(TaskStripSummary.tooltip(running) == "1/3 · Doing b · Show plan (⇧⌘K)")
        #expect(TaskStripSummary.tooltip(waiting) == "Plan 1/2 · Show plan (⇧⌘K)")
        #expect(TaskStripSummary.tooltip(done) == "2/3 · Plan complete · Show plan (⇧⌘K)")
        // The same click hides the checklist once it is showing.
        #expect(TaskStripSummary.tooltip(waiting, isOpen: true) == "Plan 1/2 · Hide plan (⇧⌘K)")
    }

    @Test @MainActor func taskStripSummaryKeepsItsWidthWhateverTheStep() {
        // The meter is `Plan 1/2` over its bar: the step in flight never widens it, so the
        // strip's pills don't shift as the plan advances.
        func size(_ items: [PlanItem]) -> CGSize {
            NSHostingController(rootView: TaskStripSummary(items: items))
                .sizeThatFits(in: CGSize(width: 600, height: ComposerStatus.stripHeight))
        }
        let longText = String(repeating: "very long active step description ", count: 6)
        let short = size([step("a", "completed"), step("b", "in_progress", active: "Build")])
        let long = size([step("a", "completed"), step("b", "in_progress", active: longText)])
        let waiting = size([step("a", "completed"), step("b", "pending")])

        #expect(short.width > 0 && short.width < 90)
        #expect(long == short)
        #expect(waiting == short)
        #expect(short.height > 0 && short.height <= ComposerStatus.stripHeight)
    }

    @Test func planDrawerTextStartsWhereTheProseDoes() {
        let typography = Typography.shared.snapshot
        for pane in [CGFloat(420), 700, 940, 1460, 3000] {
            let width = min(
                pane - 2 * NativeSessionPaneContent.horizontalPadding,
                NativeSessionPaneContent.cardWidth(for: typography))
            let inset = PlanDrawerLayout.contentInset(
                paneWidth: pane, drawerWidth: width, typography: typography)
            let prose = TranscriptDocumentView.columnMetrics(forAvailableWidth: pane, typography: typography)
            // The column's origin is rounded down to a whole point.
            #expect(abs((pane - width) / 2 + inset - prose.originX - ProseRowView.textInsetX) <= 1, "pane \(pane)")
        }
    }

    @Test func planKeepsTheCurrentStepInView() {
        // The step in flight; in reading order, so a subtask counts where it is drawn.
        let nested = [step("a", "completed"), step("b", "pending"), step("a1", "in_progress", parent: "a")]
        #expect(PlanProgress.focusStepID(nested) == "a1")
        // Nothing running: the next step still to do, blocked or not started.
        #expect(PlanProgress.focusStepID([step("a", "completed"), step("b", "blocked"), step("c", "pending")]) == "b")
        #expect(PlanProgress.focusStepID([step("a", "cancelled"), step("b", "pending")]) == "b")
        // All settled: nothing to chase.
        #expect(PlanProgress.focusStepID([step("a", "completed"), step("b", "cancelled")]) == nil)
        #expect(PlanProgress.focusStepID([]) == nil)
    }

    @Test func planStepStatusesAndTitles() {
        typealias Status = PlanProgress.Status
        #expect(Status("in_progress") == .inProgress)
        #expect(Status("blocked") == .blocked)
        #expect(Status("something new") == .pending)
        #expect(Status.completed.isSettled && Status.cancelled.isSettled)
        #expect(!Status.blocked.isSettled && !Status.inProgress.isSettled && !Status.pending.isSettled)
        #expect(Status.blocked.label == "Blocked")

        // The active form only while the step runs.
        #expect(PlanProgress.title(step("a", "in_progress", active: "Doing a")) == "Doing a")
        #expect(PlanProgress.title(step("a", "in_progress")) == "Do a")
        #expect(PlanProgress.title(step("a", "completed", active: "Doing a")) == "Do a")
    }

    @Test func planListIsCappedSoALongPlanScrollsInside() {
        let row = PlanProgress.sectionRowHeight
        // A long plan gets about a third of what it sits beside...
        #expect(PlanProgress.listCap(besideHeight: 600) == 216)
        // ...never less than five rows, however short that is, nor more than eleven, however tall.
        #expect(PlanProgress.listCap(besideHeight: 200) == 5 * row)
        #expect(PlanProgress.listCap(besideHeight: 3000) == 11 * row)
        // The activity list (or the transcript) always keeps most of the height.
        for height in stride(from: CGFloat(400), through: 1400, by: 100) {
            #expect(PlanProgress.listCap(besideHeight: height) <= height * 0.4)
        }
    }

    @Test @MainActor func projectSwitchCarriesCheckoutEvenBeforeTyping() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func composer(_ name: String) throws -> ComposerSession {
            let repo = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
            return ComposerSession(directory: repo.path, resumeSessionID: nil, launchHostID: name)
        }
        let source = try composer("deadbeef")
        let destination = try composer("cafebabe")
        defer { source.stop(); destination.stop() }
        source.worktreeChoice = .new
        source.moveDraft(to: destination)
        #expect(destination.worktreeChoice == .new)
        source.worktreeChoice = .main
        source.editor.textView.string = "review"
        source.moveDraft(to: destination)
        #expect(destination.worktreeChoice == .main)
        #expect(destination.textView?.string == "review")
        source.worktreeChoice = .new
        source.moveDraft(to: destination)
        #expect(destination.worktreeChoice == .main)
        destination.clearDraft()
        source.worktreeChoice = .automatic
        source.editor.textView.string = "check"
        source.moveDraft(to: destination)
        #expect(destination.worktreeChoice == .automatic)
        destination.clearDraft()
    }

    @Test @MainActor func projectSwitchMovesDraftIntoUnmountedEditorWithoutOverwritingAnotherDraft() {
        func composer(_ id: String) -> ComposerSession {
            ComposerSession(
                directory: FileManager.default.temporaryDirectory.path,
                resumeSessionID: nil, launchHostID: id, existingHostID: id)
        }
        let source = composer("deadbeef")
        let destination = composer("cafebabe")
        defer { source.stop(); destination.stop() }
        let prompt = "Check 🐛\n  then fix it"
        let selection = NSRange(location: 6, length: 2)
        source.editor.textView.string = prompt
        source.editor.textView.setSelectedRange(selection)
        #expect(destination.textView == nil)
        source.moveDraft(to: destination)
        #expect(source.textView?.string == "")
        #expect(destination.textView?.string == prompt)
        #expect(destination.textView?.selectedRange() == selection)

        source.replaceText(with: "other draft")
        source.moveDraft(to: destination)
        #expect(source.textView?.string == "other draft")
        #expect(destination.textView?.string == prompt)
        source.clearDraft()
        destination.clearDraft()
    }

    @Test @MainActor func planKeyTogglesTheChecklistOnlyWithAPlan() {
        // Cmd+Shift+K asks the pane to show or hide the checklist; with no plan there is
        // nothing to show, so the key is swallowed.
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        #expect(session.editor.textView.onAction?(.showPlan) == true)
        #expect(session.planToggleToken == 0)

        session.receive("plan_changed", [[["id": "a", "content": "A", "status": "pending"]]], [:])
        #expect(session.editor.textView.onAction?(.showPlan) == true)
        #expect(session.planToggleToken == 1)

        // Direct togglePlan() (used by workspace/Conductor shortcuts when focus leaves the composer)
        // behaves the same way, and conversation_reset closes the drawer.
        session.planDrawerOpen = true
        session.togglePlan()
        #expect(session.planToggleToken == 2)

        session.receive("conversation_reset", [], [:])
        #expect(session.state.plan.isEmpty)
        #expect(session.planDrawerOpen == false)
        session.togglePlan()
        #expect(session.planToggleToken == 2)
    }

    @Test func planDrawerLeavesMostOfTheTranscript() throws {
        typealias Layout = PlanDrawerLayout
        // Too short for the header and a step: no drawer.
        #expect(Layout.listMaxHeight(transcriptHeight: 60) == nil)
        // Short: at least the step in flight and the next one, and never past the transcript.
        for height in stride(from: CGFloat(100), through: 260, by: 10) {
            let list = try #require(Layout.listMaxHeight(transcriptHeight: height))
            #expect(list >= PlanProgress.sectionRowHeight)
            #expect(list + Layout.chromeHeight + Layout.bottomClearance <= height)
        }
        // Otherwise about a third, up to a fixed height; longer plans scroll.
        #expect(try #require(Layout.listMaxHeight(transcriptHeight: 700)) + Layout.chromeHeight == 245)
        #expect(try #require(Layout.listMaxHeight(transcriptHeight: 2000)) + Layout.chromeHeight == Layout.maxHeight)
    }

    @Test @MainActor func sessionPaneEffectiveCanOpenInspectorHonorsHoistedInspector() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: nil)
        // Default follows showInspector (embedded inspector = true; Peek/Conductor = false).
        #expect(SessionPaneView(pane: pane, showInspector: true).effectiveCanOpenInspector == true)
        #expect(SessionPaneView(pane: pane, showInspector: false).effectiveCanOpenInspector == false)
        // Main workspace hoists InspectorSplit outside SessionPaneView with showInspector: false.
        #expect(
            SessionPaneView(pane: pane, showInspector: false, canOpenInspector: true)
                .effectiveCanOpenInspector == true)
    }

    @Test func activityRunningCountLeavesThePlanOut() {
        // The tab's running indicator counts agents and commands; a plan with a step in
        // flight is the session working, not another running thing.
        let agents = [InspectorAgentItem(id: "a", role: "A", status: .running)]
        let commands = [InspectorCommandItem(id: "c", command: "c", status: .succeeded)]
        #expect(ActivityEntry.activeCount(agents: agents, commands: commands) == 1)
        #expect(ActivityEntry.activeCount(agents: [], commands: []) == 0)
    }

    // MARK: Phase 5 routing

    /// The catalog and the router agree: every command the menu offers has a real
    /// native route (no toast, no no-op), and every hidden one at least has a route.
    @Test func catalogMatchesTheRouter() {
        for command in CommandCatalog.builtInCommands {
            #expect(command.handling == .native, "\(command.name) is offered but not marked native")
            for name in [command.name] + command.aliases {
                let route = NativeCommands.route(for: name)
                #expect(route != nil, "\(name) is offered but the router doesn't know it")
                if case .unsupported = route { Issue.record("\(name) is offered but only toasts") }
                #expect(route != .ignore, "\(name) is offered but does nothing")
            }
        }
        for name in CommandCatalog.hiddenCommands {
            #expect(NativeCommands.route(for: name) != nil, "\(name) is hidden but the router doesn't know it")
        }
        #expect(NativeCommands.route(for: "/new fix it") == .action(.newSession(prompt: "fix it")))
        #expect(CommandCatalog().handling(for: "/new fix it") == .native)
    }

    // MARK: /btw drawer

    @Test func latestThreadPrefersTheNewestUnreadAnswer() {
        let asides: [[String: Any]] = [
            ["id": "1", "thread": "t1", "status": "done", "read": false],
            ["id": "2", "thread": "t2", "status": "done", "read": true],
            ["id": "3", "thread": "t3", "status": "running", "read": false],
        ]
        #expect(ComposerSession.latestThread(asides) == "t1")
        #expect(ComposerSession.latestThread(Array(asides.suffix(2))) == "t3")  // None unread: the newest.
        #expect(ComposerSession.latestThread([]) == nil)
        #expect(ComposerSession.threads(asides + [["id": "4", "thread": "t1"]]) == ["t1", "t2", "t3"])
    }

    @Test func nextThreadKeyIsCtrlBackslash() {
        #expect(action(42, "\\", .control) == .nextThread)
        #expect(action(12, "q", .control) == .toggleBtw)
    }

    @Test func btwAutoOpenRespectsPreference() {
        #expect(ComposerSession.shouldAutoOpen(preferences: [:]))
        #expect(ComposerSession.shouldAutoOpen(preferences: ["btw_auto_open": "on"]))
        #expect(!ComposerSession.shouldAutoOpen(preferences: ["btw_auto_open": "off"]))
    }

    @MainActor
    @Test func btwNextThreadAndToggleOrderNewestFirst() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        session.asideOrder = ["a1", "a2"]
        session.asides = [
            "a1": ["id": "a1", "thread": "t1", "question": "First?", "status": "answered", "read": true],
            "a2": ["id": "a2", "thread": "t2", "question": "Second?", "status": "answered", "read": true],
        ]
        session.openBtw(thread: "t2", focusInput: false)
        #expect(session.btwDrawer.thread?.thread == "t2")
        #expect(session.nextBtwThread())
        #expect(session.btwDrawer.thread?.thread == "t1")
        #expect(session.nextBtwThread())
        #expect(session.btwDrawer.thread?.thread == "t2")
        // Unknown slash command sets inline error and keeps draft (returns false).
        var restored = ""
        #expect(!session.submitBtw("/nope") { restored = $0 })
        #expect(session.btwError == "Unknown side command: /nope")
        #expect(restored.isEmpty)
        session.toggleBtw()
        #expect(!session.btwDrawer.isOpen)
        session.toggleBtw()
        #expect(session.btwDrawer.thread?.thread == "t2")
        session.closeBtw()
    }

    @MainActor
    @Test func bareBtwWithNoThreadsOpensAnEmptySideChat() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        #expect(ComposerSession.isBareBtw(" /btw "))
        #expect(ComposerSession.isBareBtw("/side"))
        #expect(!ComposerSession.isBareBtw("/btw why?"))
        #expect(session.submit("/btw"))
        #expect(session.btwDrawer.isOpen)
        #expect(session.btwDrawer.thread?.thread == ComposerSession.newBtwThread)
        // Thread actions need a thread; nothing reaches the host.
        #expect(!session.submitBtw("/merge") { _ in })
        #expect(session.btwError == "No side thread yet: ask a question first.")
        session.closeBtw()
        #expect(session.btwDrawer.lastThread == nil)
        // Ctrl+Q opens it the same way.
        session.toggleBtw()
        #expect(session.btwDrawer.thread?.thread == ComposerSession.newBtwThread)
        // Ctrl+\ from a new thread reaches even a single existing one.
        session.asideOrder = ["a1"]
        session.asides = ["a1": ["id": "a1", "thread": "t1", "question": "First?", "status": "answered", "read": true]]
        session.startNewBtwThread()
        #expect(session.nextBtwThread())
        #expect(session.btwDrawer.thread?.thread == "t1")
        session.closeBtw()
    }

    @MainActor
    @Test func conductorDisablesBtwCommandsAutocompleteAndDrawer() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-conductor-btw-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(directory: directory)
        let regular = try CommandCatalog.Snapshot(sessionStateJSON: Data(CommandCatalogTests.sessionState.utf8))
        store.save(regular, workspace: "/tmp/other-project")

        let session = ComposerSession(
            directory: directory.path,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef",
            catalogStore: store,
            isConductor: true)
        defer { session.stop() }

        #expect(ComposerSession.isBtwCommand("/btw"))
        #expect(ComposerSession.isBtwCommand("/btw why?"))
        #expect(ComposerSession.isBtwCommand(" /side check this"))
        #expect(!ComposerSession.isBtwCommand("/btw2"))
        #expect(!ComposerSession.isBtwCommand("what about /btw?"))

        // Excluded from pre-attach autocomplete even when `last.json` includes `/btw`.
        #expect(session.completion.catalog.find("/btw") == nil)
        #expect(session.completion.catalog.completions(before: "/bt").isEmpty)

        // Submitting `/btw` or `/side` is rejected with a toast without opening the drawer.
        #expect(!session.submit("/btw"))
        #expect(session.toast == "/btw is not supported in Conductor.")
        #expect(!session.btwDrawer.isOpen)

        #expect(!session.submit("/side why?"))
        #expect(session.toast == "/btw is not supported in Conductor.")
        #expect(!session.btwDrawer.isOpen)

        // Ctrl+Q and background aside updates never open the drawer in Conductor.
        session.toggleBtw()
        #expect(session.toast == "/btw is not supported in Conductor.")
        #expect(!session.btwDrawer.isOpen)

        session.receive("aside_changed", [["id": "a1", "thread": "t1", "status": "answered", "read": false]], [:])
        #expect(session.asides.isEmpty)
        #expect(session.btwThreadCount == 0)
        #expect(!session.btwDrawer.isOpen)

        // Live `/help` catalog also excludes `/btw` even if an older host's `session_state` listed it.
        if let raw = try JSONSerialization.jsonObject(with: Data(CommandCatalogTests.sessionState.utf8)) as? [String: Any] {
            session.receive("session_state", [raw], [:])
        }
        let helpCatalog = NativeCommands.Context.live(session: session, client: nil).catalog()
        #expect(helpCatalog.find("/btw") == nil)
        #expect(helpCatalog.find("/compact") != nil)
    }

    @Test func btwPillsTargetWord() {
        typealias S = ComposerSession
        #expect(S.btwTargetWord(model: nil, effort: nil) == nil)
        #expect(S.btwTargetWord(model: "openai:gpt-5", effort: nil) == "$openai:gpt-5")
        #expect(S.btwTargetWord(model: "openai:gpt-5", effort: "high") == "$openai:gpt-5+high")
        #expect(S.btwTargetWord(model: nil, effort: "low") == "+low")
        #expect(S.btwTargetWord(model: "opus", effort: nil) == nil)  // No provider: not a target word.
        #expect(S.btwTargetWord(model: "team:duo", effort: nil) == nil)  // Teams cannot be used in /btw.
        #expect(S.btwTargetWord(model: "team:duo", effort: "high") == "+high")
        #expect(S.btwTargetWord(model: nil, effort: "bogus") == nil)
        #expect(S.btwTargeted("why?", target: "+high") == "+high why?")
        #expect(S.btwTargeted("why?", target: nil) == "why?")
        // A question naming its own target keeps it alone.
        #expect(S.btwTargeted("why? $anthropic:opus", target: "+high") == "why? $anthropic:opus")
        #expect(S.btwTargeted("why? +low", target: "+high") == "why? +low")
        #expect(S.btwTargeted("cost is $5 +1", target: "+high") == "+high cost is $5 +1")
        // Read as the host reads target words: closing punctuation off, a provider-shaped prefix.
        #expect(S.btwTargeted("why? +low.", target: "+high") == "why? +low.")
        #expect(S.btwTargeted("see $openai:gpt-5+high,", target: "+low") == "see $openai:gpt-5+high,")
        #expect(S.btwTargeted("echo $PATH:/usr/bin", target: "+high") == "+high echo $PATH:/usr/bin")
        #expect(S.btwTargeted("is $foo: set", target: "+high") == "+high is $foo: set")
    }

    @MainActor
    @Test func btwCompletionCatalogSyncsWithThreadAndModels() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        session.asideOrder = ["a1"]
        session.asides = ["a1": ["id": "a1", "thread": "t1", "question": "Why?", "status": "answered", "read": true]]

        // New side thread: thread-only commands aren't offered yet.
        session.startNewBtwThread()
        session.btwCompletion.update(text: "/", caret: 1)
        #expect(session.btwCompletion.rows.map(\.display) == ["/stop", "/close", "/btw"])
        session.btwCompletion.update(text: "/su", caret: 3)
        #expect(session.btwCompletion.rows.isEmpty)

        // Switching to a real thread closes any open menu and unlocks thread commands.
        session.btwCompletion.update(text: "/", caret: 1)
        #expect(session.btwCompletion.isOpen)
        session.openBtw(thread: "t1", focusInput: false)
        #expect(!session.btwCompletion.isOpen)
        session.btwCompletion.update(text: "/su", caret: 3)
        #expect(session.btwCompletion.rows.map(\.display) == ["/summarize"])
        session.btwCompletion.update(text: "/me", caret: 3)
        #expect(session.btwCompletion.rows.map(\.display) == ["/merge"])
        session.btwCompletion.update(text: "/", caret: 1)
        #expect(session.btwCompletion.rows.map(\.display) == [
            "/merge", "/summarize", "/copy", "/stop", "/close", "/btw",
        ])

        // Model list updates flow into `/btw` completion too.
        session.catalogChanged([
            "commands": [],
            "models": ["anthropic:claude-opus", "openai:gpt-5"],
        ])
        session.btwCompletion.update(text: "explain $gpt", caret: 12)
        #expect(session.btwCompletion.rows.map(\.insertion) == ["$openai:gpt-5"])

        // Dismiss suppresses only the current text until reopen, text change, or close/reopen.
        session.btwCompletion.update(text: "/", caret: 1)
        #expect(session.btwCompletion.chosen == nil)
        #expect(session.btwCompletion.offered?.display == "/merge")
        session.btwCompletion.move(1)
        #expect(session.btwCompletion.chosen?.display == "/merge")
        session.btwCompletion.dismiss()
        #expect(!session.btwCompletion.isOpen)
        session.btwCompletion.update(text: "/", caret: 1)
        #expect(!session.btwCompletion.isOpen)
        session.btwCompletion.reopen(text: "/", caret: 1)
        #expect(session.btwCompletion.isOpen)

        // Closing and reopening `/btw` clears dismissed state so `/` opens again.
        session.btwCompletion.dismiss()
        session.closeBtw()
        #expect(!session.btwCompletion.isOpen)
        session.openBtw(thread: "t1", focusInput: false)
        session.btwCompletion.update(text: "/", caret: 1)
        #expect(session.btwCompletion.isOpen)
        session.closeBtw()
    }

    // MARK: Blank pane

    @Test func newPaneWithNothingSentIsBlank() {
        #expect(BlankPane.isBlank(BlankPane.Inputs()))
    }

    @Test func anythingSentOrShownMakesAPaneNotBlank() {
        var resumed = BlankPane.Inputs()
        resumed.openedAsNew = false
        var withSession = BlankPane.Inputs()
        withSession.hasSessionID = true
        var sent = BlankPane.Inputs()
        sent.hasSentInput = true
        var queued = BlankPane.Inputs()
        queued.queuedCount = 1
        var running = BlankPane.Inputs()
        running.turnRunning = true
        var withRows = BlankPane.Inputs()
        withRows.transcriptEmpty = false
        for inputs in [resumed, withSession, sent, queued, running, withRows] {
            #expect(!BlankPane.isBlank(inputs))
        }
    }

    @Test func blankIsStickyFalse() {
        // A message sent while the host boots: no session id yet, then the queue
        // drains before the host reports one. The pane stays not blank throughout.
        let idle = BlankPane.Inputs()
        #expect(!BlankPane.isBlank(idle, wasBlank: false))
        var afterSend = idle
        afterSend.hasSentInput = true
        let blank = BlankPane.isBlank(afterSend, wasBlank: true)
        #expect(!blank)
        #expect(!BlankPane.isBlank(idle, wasBlank: blank))
    }

    @Test func draftNeedsNonWhitespaceText() {
        #expect(!BlankPane.hasDraft(""))
        #expect(!BlankPane.hasDraft("  \n\t "))
        #expect(BlankPane.hasDraft(" fix it "))
        #expect(BlankPane.hasDraft("~/Library/pastes/shot.png"))
    }

    @Test func draftTitleIsTheFirstNonEmptyLineTrimmed() {
        #expect(BlankPane.draftTitle("") == nil)
        #expect(BlankPane.draftTitle(" \n  \n") == nil)
        #expect(BlankPane.draftTitle("  fix the build  \nthen the tests") == "fix the build")
        #expect(BlankPane.draftTitle("\n\n  second line first\n") == "second line first")
        #expect(BlankPane.rowTitle(draftTitle: nil) == "New session")
        #expect(BlankPane.rowTitle(draftTitle: "") == "New session")
        #expect(BlankPane.rowTitle(draftTitle: "fix the build") == "fix the build")
    }

    @Test func parsesBranchFromHEAD() {
        #expect(GitHead.branch(fromHEAD: "ref: refs/heads/master\n") == "master")
        #expect(GitHead.branch(fromHEAD: "ref: refs/heads/feature/blank-pane") == "feature/blank-pane")
        #expect(GitHead.branch(fromHEAD: "0123456789abcdef0123456789abcdef01234567\n") == "0123456")
        #expect(GitHead.branch(fromHEAD: "") == nil)
        #expect(GitHead.branch(fromHEAD: "ref: refs/heads/") == nil)
        #expect(GitHead.branch(fromHEAD: "not a head") == nil)
    }

    @Test func followsAWorktreesDotGitFile() throws {
        #expect(GitHead.gitDir(fromDotGitFile: "gitdir: /repo/.git/worktrees/wt\n", base: "/repo/.worktrees/wt")
            == "/repo/.git/worktrees/wt")
        #expect(GitHead.gitDir(fromDotGitFile: "gitdir: ../.git/modules/sub", base: "/repo/sub")
            == "/repo/.git/modules/sub")
        #expect(GitHead.gitDir(fromDotGitFile: "nonsense", base: "/repo") == nil)

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-githead-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let gitDir = root.appendingPathComponent("main/.git/worktrees/wt")
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(
            to: root.appendingPathComponent("main/.git/HEAD"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/wt-branch\n".write(
            to: gitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let worktree = root.appendingPathComponent("wt")
        let nested = worktree.appendingPathComponent("src/deep")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try "gitdir: \(gitDir.path)\n".write(
            to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        #expect(GitHead.branch(in: root.appendingPathComponent("main").path) == "main")
        #expect(GitHead.branch(in: nested.path) == "wt-branch")
        let outside = root.appendingPathComponent("plain")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        // The temp directory isn't in a repository, so nothing above it answers either.
        #expect(GitHead.branch(in: outside.path) == nil)
    }

    @Test func identityDetailShowsBranchAndWorktreeOnce() {
        #expect(BlankPane.identityDetail(branch: nil, worktree: nil) == nil)
        #expect(BlankPane.identityDetail(branch: "master", worktree: nil) == "master")
        #expect(BlankPane.identityDetail(branch: nil, worktree: "wt") == "wt")
        #expect(BlankPane.identityDetail(branch: "wt", worktree: "wt") == "wt")
        #expect(BlankPane.identityDetail(branch: "fix/x", worktree: "wt") == "fix/x · wt")
    }

    @Test func outgoingMarksSentDistinguishesNonInputCommands() {
        let prompt = ComposerSession.Outgoing.submit(text: "hi", mode: "steer")
        let cmd = ComposerSession.Outgoing.command("/status")
        let picker = ComposerSession.Outgoing.command("/model", marksSent: false)
        #expect(prompt.marksSent)
        #expect(cmd.marksSent)
        #expect(!picker.marksSent)
        #expect([picker].filter(\.marksSent).isEmpty)
    }

    @MainActor
    @Test func transcriptHasItemsTransitionsAndResetsOnDetach() {
        let controller = LiveTranscriptController()
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let documentView = TranscriptDocumentView(typography: Typography.shared.snapshot, theme: theme)
        controller.attach(sessionID: nil, hostID: nil, documentView: documentView)
        #expect(!controller.hasItems)

        let item = TranscriptItem(id: "p1", payload: .prompt(label: "You", text: "hello", isSide: false), spacingAfter: 10)
        documentView.setItems([item], pinToBottom: true)
        #expect(controller.hasItems)

        documentView.setItems([], pinToBottom: true)
        #expect(!controller.hasItems)

        documentView.setItems([item], pinToBottom: true)
        #expect(controller.hasItems)
        controller.detach()
        #expect(!controller.hasItems)
    }

    @Test func effortLevelsMatchCommandCatalog() {
        #expect(Set(ComposerSession.effortLevels) == Set(CommandCatalog.efforts))
        #expect(SessionMetadataDisplay.normalizedEffort("n/a") == nil)
        #expect(SessionMetadataDisplay.normalizedEffort("") == nil)
        #expect(SessionMetadataDisplay.normalizedEffort("default") == "default")
        #expect(SessionMetadataDisplay.normalizedEffort("high") == "high")
    }

    @Test @MainActor func persistentEffortRequiresAnExplicitAstraSessionPick() {
        let sideChat = EffortPopover(activeEffort: "high", shortcut: nil) { _ in }
        #expect(sideChat.options.map(\.id) == ComposerSession.effortLevels)
        for model in ["openai:gpt-6.3-astra", "openai-codex:gpt-6.3-astra", "openai@work:gpt-6.3-astra-2026-12-01"] {
            let picker = EffortPopover(activeEffort: "xhigh", model: model) { _ in }
            #expect(picker.options.last?.id == "persistent")
            #expect(picker.options.last?.title.contains("∞") == true)
            let session = ComposerSession(
                directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
                launchHostID: "test-persistent", seed: SessionSeed(model: model, effort: "xhigh"))
            defer { session.stop() }
            session.adjustEffort(1)
            #expect(session.pendingEffort == nil)
            session.setEffort("persistent")
            #expect(session.pendingEffort == "persistent")
            session.adjustEffort(1)
            #expect(session.state.effort == "persistent")
            session.adjustEffort(-1)
            #expect(session.pendingEffort == "xhigh")
        }
    }

    @Test @MainActor func reasoningDeadlineOnlyAppearsDuringPersistentTurns() {
        var state = HostClientState()
        state.applyActivity(["busy": true])
        #expect(state.activeReasoningDeadline == nil)
        state.applySession(["effort": "persistent", "reasoning_deadline": "2026-01-01T00:00:00.000Z"])
        #expect(state.activeReasoningDeadline == Date(timeIntervalSince1970: 1_767_225_600))
        state.applyActivity(["busy": false])
        #expect(state.activeReasoningDeadline == nil)
        state.applyActivity(["busy": true])
        #expect(state.activeReasoningDeadline == nil)
    }

    @Test @MainActor func persistentEffortRejectsOtherModelsAndProviders() {
        for model in ["openai:gpt-6.2-astra", "openai:gpt-6.3-astra-mini", "openai-chat:gpt-6.3-astra", "gpt-6.3-astra"] {
            let picker = EffortPopover(activeEffort: "high", model: model) { _ in }
            #expect(picker.options.map(\.id) == ComposerSession.effortLevels)
            let session = ComposerSession(
                directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
                launchHostID: "test-unsupported", seed: SessionSeed(model: model, effort: "high"))
            defer { session.stop() }
            session.setEffort("persistent")
            #expect(session.pendingEffort == nil)
            #expect(session.state.effort == "high")
        }
    }

    @Test func effortShortcutsPassThroughComposerTextView() {
        // Cmd+Option+N / Cmd+Option+P are handled by the workspace shortcut buttons.
        #expect(ComposerTextView.action(
            keyCode: 45, characters: "n", modifiers: [.command, .option],
            onFirstLine: true, onLastLine: true) == nil)
        #expect(ComposerTextView.action(
            keyCode: 35, characters: "p", modifiers: [.command, .option],
            onFirstLine: true, onLastLine: true) == nil)
    }

    @MainActor
    @Test func unattachedEffortChangesDoNotMutateStateOrQueueOutbox() {
        let unseeded = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "test-effort",
            seed: SessionSeed())
        defer { unseeded.stop() }

        unseeded.setEffort("high")
        unseeded.setEffort("bogus")
        unseeded.adjustEffort(1)
        unseeded.adjustEffort(-1)
        unseeded.adjustEffort(0)

        #expect(unseeded.state.effort.isEmpty)
        #expect(unseeded.pendingEffort == nil)
        #expect(!unseeded.isBusy)
        #expect(!unseeded.hasSentInput)

        // When seeded with an effort-capable model, pre-attach effort changes update
        // optimistically and record `pendingEffort` without marking the pane busy or sent.
        let seeded = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "test-effort-seeded",
            seed: SessionSeed(model: "anthropic:claude-sonnet-4-6", effort: "default"))
        defer { seeded.stop() }

        seeded.setEffort("high")
        seeded.setEffort("bogus")
        #expect(seeded.state.effort == "high")
        #expect(seeded.pendingEffort == "high")
        #expect(!seeded.isBusy)
        #expect(!seeded.hasSentInput)
    }

    @Test func relaunchDecisionFailsOnceAutomaticRetriesAreExhausted() {
        #expect(
            ComposerSession.relaunchDecision(
                connection: .starting, relaunchAttempts: 0, maxAttempts: 2, isManual: false
            ) == .keepWaiting)
        #expect(
            ComposerSession.relaunchDecision(
                connection: .reconnecting("stopped"), relaunchAttempts: 0, maxAttempts: 2, isManual: false
            ) == .keepWaiting)
        #expect(
            ComposerSession.relaunchDecision(
                connection: .failed("No session matching '819cd77e'."),
                relaunchAttempts: 0, maxAttempts: 2, isManual: false
            ) == .relaunched(attempt: 1, maxAttempts: 2))
        #expect(
            ComposerSession.relaunchDecision(
                connection: .failed("No session matching '819cd77e'."),
                relaunchAttempts: 1, maxAttempts: 2, isManual: false
            ) == .relaunched(attempt: 2, maxAttempts: 2))
        #expect(
            ComposerSession.relaunchDecision(
                connection: .failed("No session matching '819cd77e'."),
                relaunchAttempts: 2, maxAttempts: 2, isManual: false
            ) == .failed("No session matching '819cd77e'."))
        // Manual Reopen still forces a relaunch even after automatic retries were exhausted.
        #expect(
            ComposerSession.relaunchDecision(
                connection: .failed("No session matching '819cd77e'."),
                relaunchAttempts: 2, maxAttempts: 2, isManual: true
            ) == .relaunched(attempt: 1, maxAttempts: 2))
    }

    @Test func hostGoneAtRestIsReplacedQuietlyButRealFailuresAreNot() {
        let now = Date()
        func quiet(
            hostGone: Bool = true, hasSession: Bool = true, wasUp: Bool = true,
            midTurn: Bool = false, askedToStop: Bool = false, lastRelaunch: Date? = nil
        ) -> Bool {
            ComposerSession.shouldRelaunchQuietly(
                hostGone: hostGone, hasSession: hasSession, wasUp: wasUp,
                midTurn: midTurn, askedToStop: askedToStop, lastRelaunch: lastRelaunch, now: now)
        }
        #expect(quiet())
        #expect(!quiet(askedToStop: true))  // Stopped on purpose: stays stopped.
        #expect(!quiet(midTurn: true))
        #expect(!quiet(wasUp: false))  // Never came up: say why.
        #expect(!quiet(hostGone: false))  // Alive but unreachable.
        #expect(!quiet(hasSession: false))  // Nothing saved to resume.
        // One that keeps stopping shows as failed instead of looping.
        #expect(!quiet(lastRelaunch: now.addingTimeInterval(-5)))
        #expect(quiet(lastRelaunch: now.addingTimeInterval(-ComposerSession.reconnectWindow)))
    }

    @Test func hostClosedSaysWhetherTheStopWasAskedFor() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "test-asked-stop",
            seed: SessionSeed())
        defer { session.stop() }
        session.receive("host_closed", [NSNull(), true], [:])
        #expect(session.stoppedOnRequest)
        session.receive("host_closed", [NSNull(), false], [:])
        #expect(!session.stoppedOnRequest)
        session.receive("host_closed", [NSNull()], [:])  // An older host.
        #expect(!session.stoppedOnRequest)
    }

    @Test func stoppedSessionRefusesRelaunchAndManualReopenRoutesThroughTranscript() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "test-relaunch-guard",
            seed: SessionSeed())

        // While still starting, an automatic relaunch check waits without spawning.
        #expect(session.requestRelaunch(isManual: false) == .keepWaiting)

        // Manual reopen routes through `transcript.reopenHost()` when wired so the
        // transcript enters `.relaunching` before spawning.
        var transcriptReopened = false
        session.transcript.onRequestRelaunch = { isManual, _ in
            transcriptReopened = isManual
            return .relaunched(attempt: 1, maxAttempts: 2)
        }
        session.triggerManualReopen()
        #expect(transcriptReopened)
        #expect(session.transcript.connectionState == .relaunching(attempt: 1, maxAttempts: 2))

        // After stop(), delayed relaunch ticks must return `.failed` instead of spawning.
        session.stop()
        #expect(session.requestRelaunch(isManual: false) == .failed("The pane closed."))
        #expect(session.requestRelaunch(isManual: true) == .failed("The pane closed."))
    }

    /// The saved session's host can't come back by itself; sending is what retries it.
    @Test func sendingToAFailedHostReopensItAndKeepsTheMessage() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: "s1",
            launchHostID: "test-send-reopens",
            seed: SessionSeed())
        defer { session.stop() }
        var reopens = 0
        session.transcript.onRequestRelaunch = { isManual, _ in
            if isManual { reopens += 1 }
            return .relaunched(attempt: 1, maxAttempts: 2)
        }
        #expect(session.submitPrompt("while starting"))
        #expect(reopens == 0)
        session.failForTesting("The session host stopped.")
        session.send(.command("/context", marksSent: false))  // Not the user's doing.
        #expect(reopens == 0)
        #expect(session.submitPrompt("go on"))
        #expect(reopens == 1)
        session.sendSessionCommand("/continue")
        #expect(reopens == 2)
        #expect(session.outbox.filter(\.marksSent).count == 3)
    }

    /// Clicking Continue again before the host attaches must not queue a second one.
    @Test func continueWaitsOnceForTheHost() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: "s1",
            launchHostID: "test-continue-once",
            seed: SessionSeed())
        defer { session.stop() }
        #expect(!session.continueWaiting)
        session.continueFailedTurn()
        session.continueFailedTurn()
        #expect(session.continueWaiting)
        #expect(session.outbox.count == 1)
    }

    @Test func authFailurePresentationAndActivityStateFolding() {
        #expect(AuthFailurePresentation.title(for: "google-cloud") == "Google Cloud sign-in expired")
        #expect(AuthFailurePresentation.loginCommand(for: "google-cloud") == "/login google-cloud")
        #expect(AuthFailurePresentation.detail(for: "google-cloud").contains("Google Cloud"))
        #expect(AuthFailurePresentation.title(for: "openai-codex@work") == "OpenAI Codex sign-in expired")
        #expect(AuthFailurePresentation.loginCommand(for: "openai-codex@work") == "/login openai-codex@work")
        #expect(AuthFailurePresentation.title(for: "claude") == "Claude Code sign-in expired")
        #expect(AuthFailurePresentation.title(for: "antigravity") == "Antigravity sign-in expired")

        var state = HostClientState()
        state.applyActivity(["turn_outcome": "failed", "failed_auth_provider": "google-cloud"])
        #expect(state.turnOutcome == "failed")
        #expect(state.failedAuthProvider == "google-cloud")

        state.applyActivity(["failed_auth_provider": ""])
        #expect(state.failedAuthProvider.isEmpty)
    }

    @MainActor
    @Test func aConfirmationFromTheHostShowsAsABanner() {
        let session = ComposerSession(
            directory: "/tmp", resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        session.receive("flash", ["Plan mode off."], [:])
        #expect(session.toast == "Plan mode off.")
        #expect(ComposerSession.handledNotifications.contains("flash"))  // Or the host never sends it.
        #expect(ComposerSession.readingTime("Copied.") == 3)
        #expect(ComposerSession.readingTime(String(repeating: "a", count: 90)) == 6)
        #expect(ComposerSession.readingTime(String(repeating: "a", count: 900)) == 8)
    }

    @MainActor
    @Test func sessionPaneSurfacesAuthFailureReasonAndClearsOnConversationReset() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "test-auth-failure",
            existingHostID: "test-auth-failure")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: nil)

        session.receive("state", [[
            "busy": false,
            "turn_outcome": "failed",
            "failed_auth_provider": "google-cloud",
        ]], [:])
        #expect(session.state.failedAuthProvider == "google-cloud")
        #expect(pane.liveFailureReason == "Google Cloud sign-in expired")

        // Dismissing the auth failure and then clearing `failed_auth_provider` while still
        // `.failed` (e.g. after switching models with `/model`) must not resurrect the banner.
        pane.paneErrorDismissed = true
        session.receive("state", [[
            "failed_auth_provider": "",
        ]], [:])
        #expect(session.state.failedAuthProvider.isEmpty)
        #expect(pane.liveFailureReason == nil)
        #expect(pane.paneErrorDismissed == true)

        session.receive("conversation_reset", [], [:])
        #expect(session.state.failedAuthProvider.isEmpty)
        #expect(session.state.turnOutcome.isEmpty)
    }

    @Test @MainActor func theTurnClockRunsFromThePromptAcrossPhases() throws {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "test-turn-clock",
            existingHostID: "test-turn-clock")
        defer { session.stop() }
        session.attachForTesting()
        #expect(session.turnStartedAt == nil)

        // Attached mid-turn: the host's time, not when the app joined.
        session.receive("state", [[
            "busy": true, "prompt_state": "running", "prompt_started": 1000.5, "status": "Thinking…",
        ]], [:])
        #expect(session.turnStartedAt == Date(timeIntervalSince1970: 1000.5))
        session.receive("state", [["status": "Responding…"]], [:])
        #expect(session.turnStartedAt == Date(timeIntervalSince1970: 1000.5))

        // A queued prompt starts its own clock though the session never went idle.
        session.receive("state", [["prompt_started": 2000.0]], [:])
        #expect(session.turnStartedAt == Date(timeIntervalSince1970: 2000))
        session.receive("state", [["busy": false, "prompt_state": "done"]], [:])
        #expect(session.turnStartedAt == nil)

        // An older host never says, so the clock runs from when the app saw the turn.
        session.receive("state", [["busy": true, "prompt_state": "running", "prompt_started": 0]], [:])
        let seen = try #require(session.turnStartedAt)
        #expect(abs(seen.timeIntervalSinceNow) < 60)
        session.receive("state", [["status": "Running command…"]], [:])
        #expect(session.turnStartedAt == seen)
        session.receive("state", [["prompt_state": "done"]], [:])
        session.receive("state", [["prompt_state": "running"]], [:])
        #expect(try #require(session.turnStartedAt) > seen)
    }

    @Test @MainActor func clearDraftResetsScrollAndSnapsContentHeightImmediately() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "test-tall-submit",
            existingHostID: "test-tall-submit")
        defer { session.stop() }

        let editor = session.editor
        editor.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        editor.layoutSubtreeIfNeeded()
        let singleLineHeight = editor.contentHeight

        // Fill the composer with a tall multi-line prompt and scroll down inside the editor.
        let tallPrompt = (1...24).map { "Line \($0) of a tall prompt." }.joined(separator: "\n")
        editor.textView.string = tallPrompt
        editor.textView.didChangeText()
        editor.textView.sizeToFit()
        editor.layoutSubtreeIfNeeded()
        let tallHeight = editor.contentHeight
        #expect(tallHeight > singleLineHeight + 80)

        editor.contentView.scroll(to: NSPoint(x: 0, y: 120))
        editor.reflectScrolledClipView(editor.contentView)
        #expect(editor.contentView.bounds.origin.y > 0)

        var reportedHeights: [CGFloat] = []
        editor.onContentHeightChange = { reportedHeights.append($0) }

        // Clearing on submit resets scroll origin to zero, shrinks the text view, and
        // immediately reports single-line height without stale TextKit 2 usage bounds.
        session.clearDraft()
        #expect(editor.textView.string.isEmpty)
        #expect(editor.contentView.bounds.origin == .zero)
        #expect(editor.contentHeight == singleLineHeight)
        #expect(reportedHeights.last == singleLineHeight)
    }

    @Test @MainActor func clearDraftUndoableRestoresTallDraftAndHeightOnUndo() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "test-tall-clear-undo",
            existingHostID: "test-tall-clear-undo")
        defer { session.stop() }

        let editor = session.editor
        editor.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        let window = NSWindow(contentRect: editor.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor
        defer { window.contentView = nil }
        editor.layoutSubtreeIfNeeded()
        let singleLineHeight = editor.contentHeight

        let tallPrompt = (1...24).map { "Line \($0) of a tall undoable prompt." }.joined(separator: "\n")
        editor.textView.string = tallPrompt
        editor.textView.didChangeText()
        editor.textView.sizeToFit()
        editor.layoutSubtreeIfNeeded()
        let tallHeight = editor.contentHeight
        #expect(tallHeight > singleLineHeight + 80)

        let undoManager = try #require(editor.textView.undoManager)
        undoManager.removeAllActions()

        session.clearDraft(undoable: true)
        #expect(editor.textView.string.isEmpty)
        #expect(editor.contentHeight == singleLineHeight)
        #expect(undoManager.canUndo)

        undoManager.undo()
        editor.textView.sizeToFit()
        editor.layoutSubtreeIfNeeded()
        #expect(editor.textView.string == tallPrompt)
        #expect(abs(editor.contentHeight - tallHeight) <= 1)
    }

    /// The composer's height tracks its text both ways: deleting lines by typing shrinks it
    /// again, and emptying it lands on the single-line height. The editor is sized to what
    /// it reports, as SwiftUI does, so the text view's frame can't shrink on its own.
    @Test @MainActor func editorHeightShrinksWhenTypedLinesAreDeleted() throws {
        let editor = ComposerEditorView()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 600), styleMask: [.titled],
            backing: .buffered, defer: false)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 600))
        window.contentView = host
        defer { window.contentView = nil }
        host.addSubview(editor)
        editor.frame = NSRect(x: 0, y: 0, width: 420, height: editor.contentHeight)
        editor.layoutSubtreeIfNeeded()
        let singleLineHeight = editor.contentHeight

        var reported: [CGFloat] = []
        editor.onContentHeightChange = { height in
            reported.append(height)
            if abs(editor.frame.height - height) > 0.5 {
                editor.setFrameSize(NSSize(width: 420, height: height))
            }
        }
        let textView = editor.textView
        let lines = (1...8).map { "Line \($0)" }.joined(separator: "\n")
        textView.insertText(lines, replacementRange: textView.selectedRange())
        editor.layoutSubtreeIfNeeded()
        let tallHeight = try #require(reported.last)
        #expect(tallHeight > singleLineHeight + 60)

        // Delete the last four lines with the keyboard: the height comes down part way.
        let text = textView.string as NSString
        let cut = text.range(of: "\nLine 5")
        textView.setSelectedRange(NSRange(location: cut.location, length: text.length - cut.location))
        textView.deleteBackward(nil)
        editor.layoutSubtreeIfNeeded()
        let midHeight = try #require(reported.last)
        #expect(midHeight < tallHeight - 30)
        #expect(midHeight > singleLineHeight)
        #expect(abs(midHeight - editor.contentHeight) <= 0.5)

        // Delete everything: an empty composer is always at its collapsed height.
        textView.selectAll(nil)
        textView.deleteBackward(nil)
        editor.layoutSubtreeIfNeeded()
        #expect(textView.string.isEmpty)
        #expect(reported.last == singleLineHeight)
    }

    @Test @MainActor func composerHeightAnimationSnapsOnEmptyCollapseAndAnimatesWhileEditing() {
        #expect(NativeSessionPaneContent.editorHeightAnimation(hasDraft: true, reduceMotion: false) != nil)
        #expect(NativeSessionPaneContent.editorHeightAnimation(hasDraft: false, reduceMotion: false) == nil)
        #expect(NativeSessionPaneContent.editorHeightAnimation(hasDraft: false, reduceMotion: true) == nil)
    }

    @Test @MainActor func sandboxPopoverRevokesPersistentGrantsAndProtectsBuiltInAndSessionRoots() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-sandbox-revoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let projectDir = tempRoot.appendingPathComponent("repo", isDirectory: true)
        let otherProjectDir = tempRoot.appendingPathComponent("other-repo", isDirectory: true)
        let projectGrantDir = tempRoot.appendingPathComponent("proj-extra", isDirectory: true)
        let globalGrantDir = tempRoot.appendingPathComponent("global-extra", isDirectory: true)
        let sessionGrantDir = tempRoot.appendingPathComponent("session-extra", isDirectory: true)
        for dir in [projectDir, otherProjectDir, projectGrantDir, globalGrantDir, sessionGrantDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let canonicalProject = ComposerSession.canonicalSandboxPath(projectDir.path)
        let canonicalOtherProject = ComposerSession.canonicalSandboxPath(otherProjectDir.path)
        let canonicalProjectGrant = ComposerSession.canonicalSandboxPath(projectGrantDir.path)
        let canonicalGlobalGrant = ComposerSession.canonicalSandboxPath(globalGrantDir.path)
        let canonicalSessionGrant = ComposerSession.canonicalSandboxPath(sessionGrantDir.path)

        let configURL = tempRoot.appendingPathComponent("sandbox.json")
        let initialConfig: [String: Any] = [
            "shell_sandbox": true,
            "write": [canonicalGlobalGrant, "/tmp/keep-global"],
            "projects": [
                canonicalProject: [canonicalProjectGrant],
                canonicalOtherProject: [canonicalProjectGrant],
            ],
        ]
        let initialData = try JSONSerialization.data(withJSONObject: initialConfig, options: [.prettyPrinted])
        try initialData.write(to: configURL)

        let sandbox = SandboxState(
            enabled: true,
            defaultEnabled: true,
            locked: false,
            writable: [canonicalProject, canonicalSessionGrant, canonicalProjectGrant, canonicalGlobalGrant],
            sessionGrants: [canonicalSessionGrant],
            projectGrants: [canonicalProjectGrant],
            globalGrants: [canonicalGlobalGrant],
            configPath: configURL.path)

        // Built-in roots, session-only grants, and locked sandboxes are non-removable.
        #expect(SandboxPopover.removableGrantScope(for: canonicalProject, in: sandbox) == nil)
        #expect(SandboxPopover.removableGrantScope(for: canonicalSessionGrant, in: sandbox) == nil)
        #expect(SandboxPopover.removableGrantScope(for: canonicalProjectGrant, in: sandbox) == .project)
        #expect(SandboxPopover.removableGrantScope(for: canonicalGlobalGrant, in: sandbox) == .global)
        var lockedSandbox = sandbox
        lockedSandbox.locked = true
        #expect(SandboxPopover.removableGrantScope(for: canonicalProjectGrant, in: lockedSandbox) == nil)
        #expect(SandboxPopover.removableGrantScope(for: canonicalGlobalGrant, in: lockedSandbox) == nil)

        let session = ComposerSession(
            directory: projectDir.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef",
            projectPath: projectDir.path, history: PromptHistory(drafts: nil))
        defer { session.stop() }
        session.receive("session_state", [[
            "workspace": canonicalProject,
            "sandbox": [
                "enabled": true,
                "default_enabled": true,
                "locked": false,
                "writable": sandbox.writable,
                "session_grants": sandbox.sessionGrants,
                "project_grants": sandbox.projectGrants,
                "global_grants": sandbox.globalGrants,
                "config_path": configURL.path,
            ],
        ]], [:])

        // Session-only grants refuse revocation rather than pretending to revoke.
        #expect(!session.revokeSandboxWrite(canonicalSessionGrant, scope: .session, configURL: configURL))

        // Revoking a project grant updates sandbox.json (leaving other projects intact) and live state.
        #expect(session.revokeSandboxWrite(canonicalProjectGrant, scope: .project, configURL: configURL))
        #expect(!session.sandboxState.projectGrants.contains(canonicalProjectGrant))
        #expect(!session.sandboxState.writable.contains(canonicalProjectGrant))
        #expect(session.toast?.contains("Removed project write access") == true)

        let afterProject = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        #expect(afterProject["shell_sandbox"] as? Bool == true)
        let projectsAfter = try #require(afterProject["projects"] as? [String: [String]])
        #expect(projectsAfter[canonicalProject] == nil)
        #expect(projectsAfter[canonicalOtherProject] == [canonicalProjectGrant])

        // Revoking a global grant updates sandbox.json["write"] and live state.
        #expect(session.revokeSandboxWrite(canonicalGlobalGrant, scope: .global, configURL: configURL))
        #expect(!session.sandboxState.globalGrants.contains(canonicalGlobalGrant))
        #expect(!session.sandboxState.writable.contains(canonicalGlobalGrant))
        #expect(session.toast?.contains("Removed global write access") == true)

        let afterGlobal = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        #expect(afterGlobal["write"] as? [String] == ["/tmp/keep-global"])
        let attrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
