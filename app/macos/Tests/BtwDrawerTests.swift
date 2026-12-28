import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct BtwDrawerTests {
    // MARK: - Aside state decoding

    private static func stateJSON(_ overrides: [String: Any] = [:]) -> [String: Any] {
        var state: [String: Any] = [
            "id": "a1", "question": "why?", "model": "gpt", "label": "Why", "effort": "high",
            "status": "answered", "answer": "Because.", "activity": "", "error": "",
            "started": 10.5, "finished": 12.0, "thread": "t1", "conversation": NSNull(),
            "base": NSNull(), "bridged": false, "replied": true, "read": true,
        ]
        for (key, value) in overrides { state[key] = value }
        return state
    }

    @Test func stripPillLabelReflectsSideActivity() {
        typealias Pill = BtwStripPill
        #expect(Pill.label(running: 0, ready: 0, threadCount: 0) == "Side")
        #expect(Pill.label(running: 0, ready: 0, threadCount: 1) == "Side")
        #expect(Pill.label(running: 0, ready: 0, threadCount: 3) == "Side · 3")
        #expect(Pill.label(running: 0, ready: 2, threadCount: 3) == "Side · 2 ready")
        #expect(Pill.label(running: 1, ready: 2, threadCount: 3) == "Side · 1 running")
    }

    @Test func decodesAsideStateFields() throws {
        let state = try #require(AsideState(json: Self.stateJSON()))
        #expect(state.id == "a1")
        #expect(state.question == "why?")
        #expect(state.model == "gpt")
        #expect(state.effort == "high")
        #expect(state.status == "answered")
        #expect(state.answer == "Because.")
        #expect(state.started == 10.5)
        #expect(state.finished == 12.0)
        #expect(state.thread == "t1")
        #expect(state.read)
        #expect(!state.isRunning)
    }

    @Test func decodesNullsAsEmptyAndRejectsMissingID() throws {
        let state = try #require(AsideState(json: Self.stateJSON([
            "model": NSNull(), "finished": NSNull(), "status": "running", "started": 3,
        ])))
        #expect(state.model == "")
        #expect(state.finished == nil)
        #expect(state.started == 3)
        #expect(state.isRunning)
        #expect(AsideState(json: ["question": "q"]) == nil)
    }

    @Test func decodesNotifyLinesFromRealJSON() throws {
        let line = #"{"type":"notify","method":"asides","args":[[{"id":"a","question":"q","thread":"t","status":"running","started":1.0,"finished":null}]]}"#
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        guard case .asides(let states) = try #require(AsideMessage.decode(object)) else {
            Issue.record("not asides")
            return
        }
        #expect(states.map(\.id) == ["a"])
        #expect(AsideMessage.decode(["type": "notify", "method": "host_closed"]) == .hostClosed)
        #expect(AsideMessage.decode(["type": "ready"]) == nil)
        #expect(AsideMessage.decode(["type": "notify", "method": "other", "args": []]) == nil)
    }

    @Test func storeUpsertsByIDAndFiltersThreads() throws {
        var store = AsideStore()
        let first = try #require(AsideState(json: Self.stateJSON(["id": "a", "thread": "t1"])))
        let other = try #require(AsideState(json: Self.stateJSON(["id": "b", "thread": "t2"])))
        store.apply(.asides([first, other]))
        var changed = first
        changed.answer = "More."
        store.apply(.changed(changed))
        let third = try #require(AsideState(json: Self.stateJSON(["id": "c", "thread": "t1"])))
        store.apply(.changed(third))
        #expect(store.thread("t1").map(\.id) == ["a", "c"])
        #expect(store.thread("t1").first?.answer == "More.")
        #expect(store.threadCount == 2)
    }

    @Test func threadModelSeedsInitialAsidesWithoutOverwritingObserverUpdates() throws {
        let first = try #require(AsideState(json: Self.stateJSON(["id": "a", "thread": "t1", "answer": "Fresh."])))
        let second = try #require(AsideState(json: Self.stateJSON(["id": "b", "thread": "t2", "status": "running", "answer": ""])))
        let model = BtwThreadModel(host: "deadbeef", thread: "t1", initialAsides: [first])
        defer { model.stop() }
        #expect(model.asides.map(\.id) == ["a"])
        #expect(model.asides.first?.answer == "Fresh.")
        var stale = first
        stale.answer = "Stale."
        model.seed([stale, second])
        #expect(model.asides.first?.answer == "Fresh.")
        model.thread = "t2"
        #expect(model.asides.map(\.id) == ["b"])
    }

    @Test func storeThreadSummariesOrderNewestFirstWithStatusAndBridged() throws {
        var store = AsideStore()
        let first = try #require(AsideState(json: Self.stateJSON([
            "id": "a1", "thread": "t1", "question": "First?", "read": true, "bridged": "merged",
        ])))
        let follow = try #require(AsideState(json: Self.stateJSON([
            "id": "a2", "thread": "t1", "question": "Follow?", "read": false, "status": "answered",
        ])))
        let running = try #require(AsideState(json: Self.stateJSON([
            "id": "b1", "thread": "t2", "question": "Second?", "status": "running", "read": false,
        ])))
        store.apply(.asides([first, follow, running]))
        let summaries = store.threadSummaries
        #expect(summaries.map(\.id) == ["t2", "t1"])
        #expect(summaries[0].isRunning)
        #expect(!summaries[0].hasUnread)
        #expect(summaries[0].followUpCount == 0)
        #expect(!summaries[1].isRunning)
        #expect(summaries[1].hasUnread)
        #expect(summaries[1].followUpCount == 1)
        #expect(summaries[1].bridged == "merged")
    }

    @Test func sideChatLayoutSplitsOnWidePanesAndFloatsOnNarrowOnes() {
        #expect(BtwSideChatLayout.shouldUseOverlay(totalWidth: 760))
        #expect(!BtwSideChatLayout.shouldUseOverlay(totalWidth: 950))

        let splitWidth = BtwSideChatLayout.cardWidth(in: 950, fraction: 0.42, isOverlay: false)
        #expect(splitWidth >= BtwSideChatLayout.minCardWidth)
        // At its default width it leaves the main conversation at least `minMainWidth`.
        #expect(950 - BtwSideChatLayout.reservedSplitWidth(cardWidth: splitWidth) >= BtwSideChatLayout.minMainWidth)

        let overlayWidth = BtwSideChatLayout.cardWidth(in: 700, fraction: 0.55, isOverlay: true)
        #expect(overlayWidth >= BtwSideChatLayout.minCardWidth)
        #expect(overlayWidth <= 700 * BtwSideChatLayout.maxFraction)

        // Dragged wide it reaches at least half of any pane, and goes past it on a wide one.
        for width: CGFloat in [820, 950, 1200, 1800, 3000] {
            #expect(BtwSideChatLayout.cardWidth(in: width, fraction: 0.80, isOverlay: false) >= width / 2)
        }
        #expect(BtwSideChatLayout.cardWidth(in: 3000, fraction: 0.80, isOverlay: false) == 2400)

        // Over an open split inspector it takes that panel's place exactly.
        let overInspector = BtwSideChatLayout.cardWidth(in: 1200, fraction: 0.55, isOverlay: false, inspectorWidth: 380)
        #expect(overInspector == 380)
    }

    @Test func dockedSideCardSharesThePanelEdgesAndAFloatingOneIsInset() {
        #expect(BtwSideChatLayout.insets(floats: false) == SwiftUI.EdgeInsets())
        #expect(BtwSideChatLayout.reservedSplitWidth(cardWidth: 400) == 400 + ChromeStyle.panelChannelWidth)
        let inset = BtwSideChatLayout.floatingInset
        #expect(BtwSideChatLayout.insets(floats: true)
            == SwiftUI.EdgeInsets(top: inset, leading: 0, bottom: inset, trailing: inset))

        // The strip straddles a floating card's edge, and the middle of the gap beside a docked one.
        let half = BtwSideChatLayout.resizeStripWidth / 2
        #expect(BtwSideChatLayout.resizeStripOffset(floats: true) + half == 0)
        #expect(BtwSideChatLayout.resizeStripOffset(floats: false) + half == -ChromeStyle.panelChannelWidth / 2)
    }

    @Test func drawerConsumesPendingInputFocusOnce() {
        let drawer = Drawer(onFocusInput: {})
        drawer.show(host: "deadbeef", thread: "t1", focusInput: true)
        #expect(drawer.consumePendingInputFocus())
        #expect(!drawer.consumePendingInputFocus())
        drawer.show(host: "deadbeef", thread: "t2", focusInput: false)
        #expect(!drawer.consumePendingInputFocus())
        drawer.close()
    }

    // MARK: - The side chat's composer

    @MainActor
    private static func openSession(asides: [[String: Any]] = []) -> ComposerSession {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        session.asideOrder = asides.compactMap { $0["id"] as? String }
        session.asides = Dictionary(uniqueKeysWithValues: asides.map { ($0["id"] as! String, $0) })
        // Whatever this Mac's own editing mode is.
        session.btwInput.editor.textView.configureVi(ViSettings())
        return session
    }

    private static let answered: [String: Any] = [
        "id": "a1", "thread": "t1", "question": "Why?", "status": "answered", "read": true,
    ]

    private static func key(_ characters: String, code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    @MainActor
    private static func mount(_ input: BtwInput) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = input.editor
        return window
    }

    @MainActor
    @Test func sideInputFocusesSynchronouslyWhenInWindow() {
        let session = Self.openSession()
        defer { session.stop() }
        let window = Self.mount(session.btwInput)
        session.btwInput.focus()
        #expect(window.firstResponder === session.btwInput.textView)
    }

    @MainActor
    @Test func sideInputIsItsOwnEditorAndKeepsItsDraftWhenClosed() {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        session.openBtw(thread: "t1")
        let text = session.btwInput.editor.textView
        #expect(text !== session.editor.textView)
        // The hold-to-talk key dictates here, not into the main composer.
        #expect(text.dictationTarget === session.btwInput)
        text.insertText("half a thought", replacementRange: text.selectedRange())
        #expect(session.btwInput.hasDraft)
        #expect(!session.hasDraft)
        session.closeBtw()
        session.openBtw(thread: "t1")
        #expect(session.btwInput.editor.textView.string == "half a thought")
    }

    @MainActor
    @Test func referenceGoesInANewSessionsDraftUnsent() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: "after-new", launchHostID: "deadbeef", existingHostID: "deadbeef")
        let fresh = Self.openSession()
        defer { session.stop(); fresh.stop() }
        session.asideOrder = ["a1", "b1", "a2"]
        session.asides = [
            "a1": Self.stateJSON(["id": "a1", "thread": "t1", "question": "Why $openai:gpt-5?\nMore", "answer": "So.",
                                  "conversation": "saved-1", "recorded": true]),
            "b1": Self.stateJSON(["id": "b1", "thread": "t2", "question": "Other?", "answer": "No."]),
            "a2": Self.stateJSON(["id": "a2", "thread": "t1", "question": "And?", "answer": "Then.",
                                  "conversation": "", "recorded": true]),
        ]
        session.onNewSession = { fresh }
        session.referenceBtwInNewSession("t1")
        #expect(fresh.editor.textView.string == "\n\n> Side thread “Why $openai:gpt-5?” from session `saved-1`. "
            + "Read it first with `read_session`, turns in order `a1`, `a2`.")
        #expect(fresh.editor.textView.selectedRange() == NSRange(location: 0, length: 0))
        #expect(!fresh.hasSentInput)
    }

    @Test func referenceNeedsASavedAnswer() throws {
        let saved = try #require(AsideState(json: Self.stateJSON([
            "id": "a", "answer": "Yes.", "conversation": "s", "recorded": true,
        ])))
        // Answered, but asked before the session's first turn.
        var unsaved = saved
        unsaved.recorded = false
        let running = try #require(AsideState(json: Self.stateJSON(["id": "b", "status": "running", "answer": "Par"])))
        let empty = try #require(AsideState(json: Self.stateJSON(["id": "c", "status": "failed", "answer": "", "recorded": true])))
        #expect(ComposerSession.btwReference(to: []) == nil)
        #expect(ComposerSession.btwReference(to: [unsaved]) == nil)
        #expect(ComposerSession.btwReference(to: [running, empty]) == nil)
        let reference = try #require(ComposerSession.btwReference(to: [saved, empty, running]))
        #expect(reference.hasSuffix("`read_session`, turn `a`."))
    }

    @MainActor
    @Test func sideInputClosesOnlyTheSideChat() {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        let window = Self.mount(session.btwInput)
        let text = session.btwInput.editor.textView
        for event in [
            Self.key("\u{1b}", code: 53), Self.key("q", code: 12, .control), Self.key("w", code: 13, .command),
        ] {
            session.openBtw(thread: "t1")
            session.btwInput.focus()
            #expect(window.firstResponder === text)
            if event.modifierFlags.contains(.command) {
                #expect(text.performKeyEquivalent(with: event))
            } else {
                text.keyDown(with: event)
            }
            #expect(!session.btwDrawer.isOpen)
        }
        // ⌘W in the main composer stays the window's.
        #expect(session.editor.textView.onClose == nil)
    }

    @MainActor
    @Test func viEscapeLeavesInsertModeBeforeClosingTheSideChat() {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        session.openBtw(thread: "t1")
        let text = session.btwInput.editor.textView
        text.configureVi(ViSettings(enabled: true))
        text.keyDown(with: Self.key("\u{1b}", code: 53))
        #expect(text.vi?.mode == .normal)
        #expect(session.btwDrawer.isOpen)
        text.keyDown(with: Self.key("\u{1b}", code: 53))
        #expect(!session.btwDrawer.isOpen)
    }

    @MainActor
    @Test func firstSideQuestionStaysUntilItsThreadOpens() {
        let session = Self.openSession()
        defer { session.stop() }
        session.openBtw()
        let input = session.btwInput
        let text = input.editor.textView
        input.targetModel = "openai:gpt-5"
        text.insertText("Why?", replacementRange: text.selectedRange())
        input.submit()
        #expect(text.string == "Why?")
        session.openBtw(thread: "t1")
        #expect(text.string == "")
        #expect(input.targetModel == nil)
        // Up brings it back, and Down returns to the empty line.
        text.keyDown(with: Self.key("\u{f700}", code: 126))
        #expect(text.string == "Why?")
        text.keyDown(with: Self.key("\u{f701}", code: 125))
        #expect(text.string == "")
    }

    @MainActor
    @Test func aQuoteGoesWithTheFirstSideQuestionAndStaysUntilItsThreadOpens() throws {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        let quote = try #require(ComposerQuote(text: "Trap about $openai:gpt-5", origin: .memory))
        let input = session.btwInput
        let text = input.editor.textView
        text.insertText("half a thought", replacementRange: text.selectedRange())
        session.askBtw(about: quote)
        #expect(session.btwDrawer.thread?.thread == ComposerSession.newBtwThread)
        #expect(text.string == "half a thought" && input.quotes == [quote])
        input.targetEffort = "high"
        input.submit()
        #expect(input.quotes == [quote])
        // The model the quote mentions doesn't stand in for the pill's pick.
        guard case .command(let sent, _) = try #require(session.outbox.last) else {
            Issue.record("not a command")
            return
        }
        #expect(sent == "/btw +high half a thought\n\n> From the memories agents keep:\n>\n> Trap about $openai:gpt-5")
        session.openBtw(thread: "t9")
        #expect(input.quotes.isEmpty && text.string == "")

        // Edited after sending: the new words stay, but the quote has gone with the first ones.
        text.insertText("why?", replacementRange: text.selectedRange())
        session.askBtw(about: quote)
        input.submit()
        text.insertText(" And when?", replacementRange: text.selectedRange())
        session.openBtw(thread: "t10")
        #expect(input.quotes.isEmpty && text.string == "why? And when?")
    }

    @Test func onlyQuestionsTakeTheSideChatsQuotes() {
        for text in ["why?", "/etc/hosts looks odd", "/btw why?", "!wow"] {
            #expect(ComposerSession.isBtwQuestion(text), "\(text)")
        }
        for text in ["/btw", "/copy", "/merge keep it short", "/close"] {
            #expect(!ComposerSession.isBtwQuestion(text), "\(text)")
        }
    }

    @MainActor
    @Test func refusedFirstSideQuestionIsKeptAndCanBeSentAgain() {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        var sends = 0
        let observer = session.userSubmits.sink { _ in sends += 1 }
        defer { observer.cancel() }
        session.startNewBtwThread()
        let input = session.btwInput
        let text = input.editor.textView
        text.insertText("Why?", replacementRange: text.selectedRange())
        input.submit()
        input.submit()
        #expect(sends == 1)
        // A different effort is a different request.
        input.targetEffort = "high"
        input.submit()
        #expect(sends == 2)
        input.resendDelay = 0
        input.submit()
        #expect(sends == 3)
        // An older thread is not the one it started; a thread that is new clears it.
        session.selectBtwThread("t1")
        #expect(text.string == "Why?")
        session.openBtw(thread: "t2")
        #expect(text.string == "")
    }

    @MainActor
    @Test func unsentSideDraftSurvivesSwitchingThreads() {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        session.startNewBtwThread()
        let text = session.btwInput.editor.textView
        text.insertText("Not sent", replacementRange: text.selectedRange())
        session.selectBtwThread("t1")
        #expect(text.string == "Not sent")
        // Ctrl+C clears it, as the main composer does, and Up finds it again.
        text.keyDown(with: Self.key("c", code: 8, .control))
        #expect(text.string == "")
        text.keyDown(with: Self.key("\u{f700}", code: 126))
        #expect(text.string == "Not sent")
    }

    @MainActor
    @Test func sideInputCompletesItsOwnCommandsAndNeverChangesTheSendMode() {
        let session = Self.openSession(asides: [Self.answered])
        defer { session.stop() }
        session.openBtw(thread: "t1")
        let text = session.btwInput.editor.textView
        session.btwInput.editor.applyColors(foreground: .textColor, accent: .pcodeSideThread)
        text.insertText("/su", replacementRange: text.selectedRange())
        #expect(session.btwCompletion.isOpen)
        #expect(!session.completion.isOpen)
        text.keyDown(with: Self.key("\t", code: 48))
        #expect(text.string.hasPrefix("/summarize"))
        #expect(text.commandMark?.style == .chip)
        let mode = session.nextSendMode
        text.keyDown(with: Self.key("s", code: 1, .control))
        // Control-S here switches the side thread's own mode, between the two it has.
        #expect(session.nextSendMode == mode)
        #expect(session.btwInput.sendMode == .queue)
        text.keyDown(with: Self.key("s", code: 1, .control))
        #expect(session.btwInput.sendMode == .steering)
    }

    // MARK: - Aside → transcript items

    private static func aside(
        _ id: String, status: String = "answered", answer: String = "Because.", error: String = "",
        activity: String = ""
    ) -> AsideState {
        var aside = AsideState(id: id, question: "Question \(id)?")
        aside.model = "gpt"
        aside.effort = "high"
        aside.status = status
        aside.answer = answer
        aside.error = error
        aside.activity = activity
        aside.started = 100
        aside.finished = status == "running" ? nil : 104
        aside.thread = "t"
        return aside
    }

    @Test func answeredAsideIsSidePromptThenProse() {
        let items = BtwThread.items(for: [Self.aside("a"), Self.aside("b")], docked: false)
        #expect(items.map(\.id) == ["btw-a-prompt", "btw-a-md-0-0", "btw-b-prompt", "btw-b-md-0-0"])
        guard case .prompt(let label, let text, let isSide) = items[0].payload else {
            Issue.record("not a prompt")
            return
        }
        // The drawer's layout and header already say it's /btw and where it runs.
        #expect(label == "")
        #expect(text == "Question a?")
        #expect(isSide)
        if case .prompt(let followUp, _, _) = items[2].payload { #expect(followUp == "") }
        guard case .prose(let markdown, _, _, let showCopy, _, _) = items[1].payload else {
            Issue.record("not prose")
            return
        }
        #expect(markdown == "Because.")
        #expect(showCopy == true)
    }

    @Test func runningAsideShowsActivityWithSpinnerUnlessDocked() throws {
        let running = Self.aside("a", status: "running", answer: "Part", activity: "Searching…")
        let boot = Date(timeIntervalSinceReferenceDate: 870)
        let items = BtwThread.items(for: [running], docked: false, bootDate: boot)
        #expect(items.map(\.id) == ["btw-a-prompt", "btw-a-md-0-0", "btw-a-status"])
        guard case .tool(let call, _) = try #require(items.last).payload else {
            Issue.record("not a tool row")
            return
        }
        #expect(call.isRunning)
        #expect(call.name == "Searching…")
        #expect(call.startedAt == Date(timeIntervalSinceReferenceDate: 970))
        // The same input renders the same row: no rewrite on every update.
        let again = { BtwThread.items(for: [running], docked: false) }
        #expect(TranscriptItemSync.plan(from: again(), to: again()).isEmpty)
        let docked = BtwThread.items(for: [running], docked: true)
        #expect(docked.map(\.id) == ["btw-a-prompt", "btw-a-md-0-0"])
    }

    @Test func failedAndEmptyAnswersSayWhy() throws {
        let failed = Self.aside("a", status: "failed", answer: "", error: "rate limited")
        let items = BtwThread.items(for: [failed], docked: true)
        #expect(items.map(\.id) == ["btw-a-prompt", "btw-a-status"])
        guard case .tool(let call, _) = try #require(items.last).payload else {
            Issue.record("not a tool row")
            return
        }
        #expect(call.failed)
        #expect(call.name == "failed")
        #expect(call.detail == "rate limited")
        #expect(call.elapsedSeconds == 4)

        let cancelled = BtwThread.items(for: [Self.aside("b", status: "cancelled", answer: "")], docked: false)
        guard case .tool(let none, _) = try #require(cancelled.last).payload else {
            Issue.record("not a tool row")
            return
        }
        #expect(!none.failed)
        #expect(none.detail == "no answer")
    }

    // MARK: - Incremental sync

    @Test func syncUpsertsChangedAndNewRowsAndRemovesGoneOnes() {
        let running = Self.aside("a", status: "running", answer: "Par", activity: "")
        var settled = running
        settled.status = "answered"
        settled.answer = "Partial answer."
        settled.finished = 104
        let old = BtwThread.items(for: [running], docked: false)
        let new = BtwThread.items(for: [settled, Self.aside("b")], docked: false)
        let steps = TranscriptItemSync.plan(from: old, to: new)
        #expect(steps == [
            .remove("btw-a-status"),
            .upsert("btw-a-md-0-0", at: 1),
            .upsert("btw-b-prompt", at: 2),
            .upsert("btw-b-md-0-0", at: 3),
        ])
        #expect(TranscriptItemSync.plan(from: new, to: new).isEmpty)
        #expect(TranscriptItemSync.plan(from: [], to: new) == [.reset])
        // Another thread shares no rows: start over.
        #expect(TranscriptItemSync.plan(from: new, to: BtwThread.items(for: [Self.aside("z")], docked: false)) == [.reset])
    }

    @Test func insertionIndexSkipsPreservedRowsAfterThePredecessor() {
        func row(_ id: String) -> TranscriptItem {
            TranscriptItem(id: id, payload: .note(text: id, tone: .info), spacingAfter: 0)
        }
        let raw = [row("p"), row("btw-stream-a-b0"), row("btw-stream-a-b1"), row("q")]
        let new = [row("p"), row("status"), row("q")]
        let preserved = BtwAnswerStreamer.isStreamRow
        #expect(TranscriptItemSync.insertionIndex(of: 1, in: new, raw: raw, preserving: preserved) == 3)
        #expect(TranscriptItemSync.insertionIndex(of: 0, in: new, raw: raw, preserving: preserved) == 0)
        // Without preserved rows it is the index itself.
        #expect(TranscriptItemSync.insertionIndex(of: 1, in: new, raw: [row("p"), row("q")], preserving: { _ in false }) == 1)
    }

    @MainActor
    private func streamingDocument() -> (BtwTranscriptHostView, NSWindow) {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let hostView = BtwTranscriptHostView(typography: Typography.shared, theme: theme)
        hostView.frame = NSRect(x: 0, y: 0, width: 420, height: 280)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostView
        return (hostView, window)
    }

    @MainActor
    @Test func runningAnswerStreamsAfterItsQuestionWithStatusBelow() throws {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()

        var asking = Self.aside("a", status: "running", answer: "", activity: "Thinking…")
        streamer.sync([asking], docked: false, into: doc)
        #expect(doc.rawItems.map(\.id) == ["btw-a-prompt", "btw-a-status"])
        #expect(streamer.liveID == nil)

        // Text arrives: it streams as settled blocks right after the question, status below.
        asking.answer = "First paragraph.\n\nSecond"
        asking.activity = "Responding…"
        streamer.sync([asking], docked: false, into: doc)
        #expect(streamer.liveID == "a")
        let ids = doc.rawItems.map(\.id)
        #expect(ids.first == "btw-a-prompt")
        #expect(ids.last == "btw-a-status")
        #expect(ids.contains("btw-stream-a-b0"))
        // The unfinished paragraph isn't committed yet.
        #expect(!ids.contains("btw-stream-a-b1"))
        #expect(!ids.contains("btw-a-md-0-0"))

        // It settles: the tail commits, the status row goes, and the answer gets Copy.
        var answered = asking
        answered.answer = "First paragraph.\n\nSecond paragraph."
        answered.status = "answered"
        answered.finished = 104
        streamer.sync([answered], docked: false, into: doc)
        #expect(streamer.liveID == nil)
        #expect(doc.rawItems.map(\.id) == ["btw-a-prompt", "btw-stream-a-b0", "btw-stream-a-b1"])
        guard case .prose(_, _, _, let showCopy, _, _) = try #require(doc.rawItems.last).payload else {
            Issue.record("not prose")
            return
        }
        #expect(showCopy)

        // A follow-up lands after the streamed answer.
        streamer.sync([answered, Self.aside("b", status: "running", answer: "", activity: "")], docked: false, into: doc)
        #expect(doc.rawItems.map(\.id) == [
            "btw-a-prompt", "btw-stream-a-b0", "btw-stream-a-b1", "btw-b-prompt", "btw-b-status",
        ])
    }

    /// How far below the viewport's top the streamed answer's first row is.
    @MainActor
    private func answerTop(_ hostView: BtwTranscriptHostView) throws -> CGFloat {
        let doc = hostView.scrollView.transcriptDocumentView
        let start = try #require(Narration.latestAnswerStart(in: doc.items))
        return doc.layoutEngine.entries[start.index].yOffset
            - hostView.scrollView.contentView.bounds.origin.y - hostView.scrollView.contentInsets.top
    }

    private static let longAnswer = (0..<40)
        .map { "Paragraph \($0) with enough words to wrap in a narrow drawer.\n\n" }.joined()

    @MainActor
    @Test func streamingStopsWithTheAnswerAtTheTop() throws {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        // Out of a window there is no glide to wait for.
        window.contentView = nil
        hostView.layoutSubtreeIfNeeded()
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()
        streamer.sync([Self.aside("a", status: "running", answer: "")], docked: false, into: doc)
        hostView.scrollView.needsLayout = true
        hostView.layoutSubtreeIfNeeded()
        streamer.sync([Self.aside("a", status: "running", answer: Self.longAnswer)], docked: false, into: doc)
        #expect(doc.following.isHoldingAnswer)
        #expect(abs(try answerTop(hostView) - ScrollFollowing.answerTopMargin) < 1)

        streamer.sync([Self.aside("a", answer: Self.longAnswer + "Done.")], docked: false, into: doc)
        hostView.layoutSubtreeIfNeeded()
        #expect(abs(try answerTop(hostView) - ScrollFollowing.answerTopMargin) < 1)
    }

    /// Drawn before the drawer has a size, answered or still answering.
    @MainActor
    @Test(arguments: ["answered", "running"])
    func openingLandsOnTheAnswersFirstLine(status: String) throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let hostView = BtwTranscriptHostView(typography: .shared, theme: theme)
        let doc = hostView.scrollView.transcriptDocumentView
        let asides = [Self.aside("a", answer: Self.longAnswer), Self.aside("b", status: status, answer: Self.longAnswer)]
        BtwAnswerStreamer().sync(asides, docked: false, into: doc)
        hostView.frame = NSRect(x: 0, y: 0, width: 420, height: 280)
        hostView.layoutSubtreeIfNeeded()
        #expect(abs(try answerTop(hostView) - ScrollFollowing.answerTopMargin) < 1)
    }

    /// The answer's last words used to stay held back and half faded while a tool ran.
    @MainActor
    @Test func textBeforeAToolCallFinishesWhileTheToolRuns() throws {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        doc.reveals.paceMode = .typed
        doc.liveTurn.minimumDraftInterval = 0
        let streamer = BtwAnswerStreamer()
        func prose() -> [String] {
            doc.rawItems.compactMap {
                guard case .prose(let markdown, _, _, _, _, _) = $0.payload else { return nil }
                return markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        var aside = Self.aside("a", status: "running", answer: "", activity: "Thinking…")
        streamer.sync([aside], docked: false, into: doc)
        aside.answer = "I'll load the tools and start one."
        aside.activity = "Responding…"
        streamer.sync([aside], docked: false, into: doc)
        #expect(prose() == ["I'll load the tools and start"])
        #expect(doc.reveals.state(of: "btw-stream-a-b0") != nil)

        aside.activity = "Waiting for model…"
        streamer.sync([aside], docked: false, into: doc)
        #expect(prose() == ["I'll load the tools and start one."])
        for _ in 0..<240 { doc.stepDisplayLinkForTesting(dt: 1.0 / 120) }
        #expect(doc.reveals.state(of: "btw-stream-a-b0") == nil)
        #expect(doc.rawItems.last?.id == "btw-a-status")

        // What it says next is a message of its own, above the status row.
        aside.answer += "\n\n- Started\n- Running now"
        aside.activity = "Responding…"
        streamer.sync([aside], docked: false, into: doc)
        aside.activity = "Run shell · ls"
        streamer.sync([aside], docked: false, into: doc)
        #expect(prose() == ["I'll load the tools and start one.", "- Started\n- Running now"])
        #expect(doc.rawItems.map(\.id) == [
            "btw-a-prompt", "btw-stream-a-b0", "btw-stream-a-2-b0", "btw-a-status",
        ])

        // Ending without another word still puts Copy on the answer.
        aside.activity = ""
        streamer.sync([aside], docked: false, into: doc)
        aside.status = "answered"
        aside.finished = 104
        streamer.sync([aside], docked: false, into: doc)
        #expect(doc.rawItems.map(\.id) == ["btw-a-prompt", "btw-stream-a-b0", "btw-stream-a-2-b0"])
        guard case .prose(_, _, _, let showCopy, _, _) = try #require(doc.rawItems.last).payload else {
            Issue.record("not prose")
            return
        }
        #expect(showCopy)
    }

    @MainActor
    @Test func answerFailingAsTheThreadStartsOverStillSaysWhy() {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()
        let first = Self.aside("a")
        var live = Self.aside("b", status: "running", answer: "Looking ", activity: "Responding…")
        streamer.sync([first, live], docked: false, into: doc)
        live.status = "failed"
        live.error = "rate limited"
        live.activity = ""
        // Another order can't be synced row by row, so the thread is drawn afresh.
        streamer.sync([live, first], docked: false, into: doc)
        #expect(doc.rawItems.contains { $0.id == "btw-b-status" })
    }

    @MainActor
    @Test func answerSettlingAndFollowUpInOneUpdateKeepOrder() {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()

        var a = Self.aside("a", status: "running", answer: "One.\n\nTwo", activity: "")
        streamer.sync([a], docked: false, into: doc)
        // In one update: A settles and the follow-up B starts answering.
        a.status = "answered"
        a.answer = "One.\n\nTwo."
        a.finished = 104
        let b = Self.aside("b", status: "running", answer: "Bee.\n\nMore", activity: "")
        streamer.sync([a, b], docked: false, into: doc)

        let ids = doc.rawItems.map(\.id)
        let bPrompt = ids.firstIndex(of: "btw-b-prompt")
        let lastA = ids.lastIndex { $0.hasPrefix("btw-stream-a-") }
        #expect(lastA != nil && bPrompt != nil && lastA! < bPrompt!)
        // B streams right away, its status below its first block.
        #expect(streamer.liveID == "b")
        #expect(ids.contains("btw-stream-b-b0"))
        #expect(ids.last == "btw-b-status")
    }

    // MARK: - Messages sent mid-answer

    @Test func anAnswerSplitsAtTheMessagesSentWhileItRan() {
        func split(_ answer: String) -> [String] {
            let parts = BtwAnswerPart.parts(of: answer)
            // Nothing is lost between them, so a streamed answer can be fed by offset.
            #expect(parts.first?.range.lowerBound == 0)
            #expect(parts.last?.range.upperBound == answer.count)
            #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.range.upperBound == $1.range.lowerBound })
            return parts.map { ($0.isFromUser ? "you:" : "") + $0.text }
        }
        #expect(split("Just text.") == ["Just text."])
        #expect(split("> **You:** one\n>\n> two") == ["you:one\n\ntwo"])
        #expect(split("Hi.\n\n> **You:** one\n\n> **You:** two\n\nDone.\n")
            == ["Hi.\n\n", "you:one", "\n\n", "you:two", "\n\nDone.\n"])
        // The model's own quotes and examples stay its own.
        for own in ["> A quote", "So:\n> **You:** inline", "```\n\n> **You:** example\n```"] {
            #expect(split(own) == [own])
        }
        // Code before a message, however it is fenced, doesn't hide the message.
        for code in ["```\ncode\n```\t", "- ```sh\n  ls\n  ```", "1. ~~~\n   ls\n   ~~~", "```ls``` lists files."] {
            #expect(split(code + "\n\n> **You:** one").last == "you:one")
        }
    }

    private static func userMessages(_ items: [TranscriptItem]) -> [String] {
        items.compactMap { item in
            guard case .prompt("", let text, isSide: true) = item.payload else { return nil }
            return text
        }
    }

    @MainActor
    @Test func aMessageSentMidAnswerIsDrawnLikeTheQuestion() {
        let answer = "Looking.\n\n> **You:** only the tests\n\nDone."
        let whole = BtwThread.items(for: [Self.aside("a", answer: answer)], docked: true)
        #expect(whole.map(\.id) == ["btw-a-prompt", "btw-a-md-0-0", "btw-a-steer-1", "btw-a-md-2-0"])
        #expect(Self.userMessages(whole) == ["Question a?", "only the tests"])

        // Streamed, each stretch arriving alone, with the status row staying last.
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()
        for text in ["Looking.", "Looking.\n\n> **You:** only the tests", "Looking.\n\n> **You:** only the tests\n\nDo"] {
            streamer.sync([Self.aside("a", status: "running", answer: text, activity: "Responding…")], docked: false, into: doc)
            #expect(doc.rawItems.last?.id == "btw-a-status")
        }
        streamer.sync([Self.aside("a", answer: answer)], docked: false, into: doc)
        #expect(doc.rawItems.map(\.id)
            == ["btw-a-prompt", "btw-stream-a-b0", "btw-stream-a-steer-1", "btw-stream-a-2-b0"])
        #expect(Self.userMessages(doc.rawItems) == ["Question a?", "only the tests"])
        #expect(doc.rawItems.last?.plainText == "Done.")
    }

    @MainActor
    @Test func anAnswerStoppedWithOnlyAMessageInItSaysSo() {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()
        let sent = "> **You:** one"
        streamer.sync([Self.aside("a", status: "running", answer: "")], docked: true, into: doc)
        streamer.sync([Self.aside("a", status: "running", answer: sent)], docked: true, into: doc)
        streamer.sync([Self.aside("a", status: "cancelled", answer: sent)], docked: true, into: doc)
        #expect(doc.rawItems.map(\.id) == ["btw-a-prompt", "btw-stream-a-steer-0", "btw-a-status"])
    }

    @MainActor
    @Test func aMessageSentBeforeAnyAnswerTextStreamsFirst() {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()
        streamer.sync([Self.aside("a", status: "running", answer: "")], docked: true, into: doc)
        let sent = "> **You:** one\n\n> **You:** two"
        streamer.sync([Self.aside("a", status: "running", answer: sent)], docked: true, into: doc)
        #expect(Self.userMessages(doc.rawItems) == ["Question a?", "one", "two"])
        streamer.sync([Self.aside("a", answer: sent + "\n\nDone.")], docked: true, into: doc)
        #expect(Self.userMessages(doc.rawItems) == ["Question a?", "one", "two"])
        #expect(doc.rawItems.last?.plainText == "Done.")
    }

    @MainActor
    @Test func rewrittenAnswerAndNewThreadDrawWholeAnswers() {
        let (hostView, window) = streamingDocument()
        defer { _ = window }
        let doc = hostView.scrollView.transcriptDocumentView
        let streamer = BtwAnswerStreamer()

        var running = Self.aside("a", status: "running", answer: "Old text\n", activity: "")
        streamer.sync([running], docked: true, into: doc)
        #expect(streamer.liveID == "a")

        // Text that no longer extends what was fed goes back to drawn rows.
        running.answer = "Different.\n\nNext"
        streamer.sync([running], docked: true, into: doc)
        #expect(streamer.liveID == "a")
        #expect(streamer.fed["a"] == "Different.\n\nNext")
        let streamed = doc.rawItems.filter { BtwAnswerStreamer.isStreamRow($0.id) }.map(\.plainText).joined()
        #expect(streamed.contains("Different."))
        #expect(!streamed.contains("Old"))

        // Opening a thread whose answers are done draws them whole, with nothing streaming.
        let other = BtwAnswerStreamer()
        let (otherHost, otherWindow) = streamingDocument()
        defer { _ = otherWindow }
        other.sync([Self.aside("z")], docked: false, into: otherHost.scrollView.transcriptDocumentView)
        #expect(otherHost.scrollView.transcriptDocumentView.rawItems.map(\.id) == ["btw-z-prompt", "btw-z-md-0-0"])
        #expect(other.liveID == nil)
    }

    // MARK: - Hints

    @Test func hintsFollowTheBtwDrawerRules() {
        let undocked = BtwHints.hints(docked: false, others: true, nextThreadKey: "⌃P \\")
        #expect(undocked.map(\.key) == ["↩", "⌃P \\", "esc"])
        #expect(undocked.map(\.label) == ["Reply in editor", "Next thread", "Close"])
        #expect(undocked.map(\.keep) == [true, false, true])
        let docked = BtwHints.hints(docked: true, others: false, nextThreadKey: "⌃\\")
        #expect(docked.map(\.key) == ["esc"])
    }

    // MARK: - Observer against a socket

    @Test func observerStreamsAsidesThenNotesTheHostStopping() async throws {
        let path = "/tmp/pcode-btw-\(UUID().uuidString.prefix(8)).sock"
        let server = try FakeHost(path: path, lines: [
            #"{"type":"ready","version":2}"#,
            #"{"type":"notify","method":"asides","args":[[{"id":"a","question":"q","thread":"t"}]]}"#,
            #"{"type":"notify","method":"aside_changed","args":[{"id":"a","question":"q","thread":"t","answer":"hi"}]}"#,
        ])
        defer { server.close() }
        let events = EventBox()
        let observer = AsideObserver(host: "deadbeef", socketPath: path) { events.append($0) }
        observer.start()
        defer { observer.stop() }
        for _ in 0..<200 where !events.all.contains(.note(AsideObserver.stoppedMessage)) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let all = events.all
        #expect(server.hello.contains(#""type":"observe""#))
        #expect(server.hello.contains(#""version":2"#))
        var store = AsideStore()
        for case .message(let message) in all { store.apply(message) }
        #expect(store.thread("t").map(\.answer) == ["hi"])
        #expect(all.last == .note(AsideObserver.stoppedMessage))
    }

    @Test func observerNotesAMissingHost() async throws {
        let events = EventBox()
        let observer = AsideObserver(host: "deadbeef", socketPath: "/tmp/pcode-btw-missing.sock") {
            events.append($0)
        }
        observer.start()
        defer { observer.stop() }
        for _ in 0..<100 where events.all.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(events.all.first == .note("Session deadbeef is not running."))
    }

    @MainActor
    @Test func drawerSwallowsQToReturnFocusWithoutForwardingToComposer() throws {
        let typo = TypographySnapshot(style: .sansAndMono, size: 13, weight: .regular, codeFamilyAvailable: false)
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let doc = TranscriptDocumentView(typography: typo, theme: theme)
        doc.frame = NSRect(x: 0, y: 0, width: 360, height: 240)
        doc.setItems(BtwThread.items(for: [Self.aside("a")], docked: true), pinToBottom: true)

        final class SpyView: NSView {
            var forwarded: [String] = []
            override var acceptsFirstResponder: Bool { true }
            override func keyDown(with event: NSEvent) {
                forwarded.append(event.charactersIgnoringModifiers ?? "")
            }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
            styleMask: [.titled], backing: .buffered, defer: false)
        let spy = SpyView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 240))
        root.addSubview(doc)
        root.addSubview(spy)
        window.contentView = root

        var returnedFocus = 0
        doc.swallowsQToReturnFocus = true
        doc.onReturnFocusToComposer = {
            returnedFocus += 1
            window.makeFirstResponder(spy)
        }

        _ = window.makeFirstResponder(doc)
        doc.selectAll(nil)
        #expect(doc.textSelection.selection != nil)
        let qEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12))
        doc.keyDown(with: qEvent)
        #expect(returnedFocus == 1)
        #expect(doc.textSelection.selection == nil)
        #expect(spy.forwarded.isEmpty)

        // Any other plain character still returns focus and forwards to the composer.
        _ = window.makeFirstResponder(doc)
        let aEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        doc.keyDown(with: aEvent)
        #expect(returnedFocus == 2)
        #expect(spy.forwarded == ["a"])
    }

    @MainActor
    @Test func drawerFileLinkClickInvokesOnInspectFileInsteadOfExternalEditor() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-btw-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("implementation_plan.md")
        try "# Plan\nline 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let suiteName = "PCodeBtwDrawerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let typography = Typography(defaults: defaults, codeFamilyAvailable: false)

        let linkTarget = "\(fileURL.absoluteString)#L10-L20"
        let items = BtwThread.items(
            for: [Self.aside("a", answer: "See [implementation_plan.md](\(linkTarget)).")],
            docked: false)
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let hostView = BtwTranscriptHostView(typography: typography, theme: theme)
        hostView.frame = NSRect(x: 0, y: 0, width: 420, height: 280)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostView

        var inspected: [(path: String, startLine: Int?, endLine: Int?)] = []
        var focusReturned = 0
        let representable = BtwTranscriptRepresentable(
            asides: [],
            docked: false,
            theme: theme,
            typography: typography,
            onFocusTerminal: { focusReturned += 1 },
            onClose: {},
            onInspectFile: { path, startLine, endLine in
                inspected.append((path, startLine, endLine))
            })
        representable.wire(hostView)

        let doc = hostView.scrollView.transcriptDocumentView
        doc.setItems(items, pinToBottom: true)
        hostView.layoutSubtreeIfNeeded()
        doc.layoutSubtreeIfNeeded()

        func findLinkBlock(in view: NSView) -> TextKit2BlockView? {
            if let block = view as? TextKit2BlockView,
               let text = block.textContentStorage.attributedString?.string,
               text.contains("implementation_plan.md")
            {
                return block
            }
            for child in view.subviews {
                if let found = findLinkBlock(in: child) { return found }
            }
            return nil
        }

        let blockView = try #require(findLinkBlock(in: doc))
        let text = try #require(blockView.textContentStorage.attributedString?.string) as NSString
        let range = text.range(of: "implementation_plan.md")
        #expect(range.location != NSNotFound)
        let linkRect = try #require(blockView.boundingRect(forUTF16: range))
        let localMid = CGPoint(x: linkRect.midX, y: linkRect.midY)
        let windowPoint = blockView.convert(localMid, to: nil)

        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0))
        doc.mouseDown(with: down)
        doc.mouseUp(with: up)

        #expect(inspected.count == 1)
        #expect(inspected.first?.path == fileURL.path)
        #expect(inspected.first?.startLine == 10)
        #expect(inspected.first?.endLine == 20)
        #expect(focusReturned == 0)

        // Re-wiring without an inspector handler clears onInspectFile cleanly.
        let unwired = BtwTranscriptRepresentable(
            asides: [],
            docked: false,
            theme: theme,
            typography: typography,
            onFocusTerminal: {},
            onClose: {},
            onInspectFile: nil)
        unwired.wire(hostView)
        #expect(doc.onInspectFile == nil)
    }

    @Test func inspectFileHandlerBranchesForStandalonePaneAndFallback() throws {
        // Standalone Ghostty windows (not a session pane) get no inspector handler.
        let standalone = Drawer.makeInspectFileHandler(
            isSessionPane: false,
            openInInspector: { _, _, _ in true },
            openExternal: { _, _ in true },
            beep: {})
        #expect(standalone == nil)

        // Session panes route to the inspector when attached without touching the external fallback.
        var inspectorCalls: [(String, Int?, Int?)] = []
        var externalCalls: [(String, Int?)] = []
        var beeps = 0
        let attached = try #require(Drawer.makeInspectFileHandler(
            isSessionPane: true,
            openInInspector: { path, start, end in
                inspectorCalls.append((path, start, end))
                return true
            },
            openExternal: { path, line in
                externalCalls.append((path, line))
                return true
            },
            beep: { beeps += 1 }))
        attached("/tmp/plan.md", 12, 18)
        #expect(inspectorCalls.count == 1)
        #expect(inspectorCalls.first?.0 == "/tmp/plan.md")
        #expect(inspectorCalls.first?.1 == 12)
        #expect(inspectorCalls.first?.2 == 18)
        #expect(externalCalls.isEmpty)
        #expect(beeps == 0)

        // If the pane is gone mid-teardown, fall back to the external editor and beep only on failure.
        let detached = try #require(Drawer.makeInspectFileHandler(
            isSessionPane: true,
            openInInspector: { _, _, _ in false },
            openExternal: { path, line in
                externalCalls.append((path, line))
                return line == 5
            },
            beep: { beeps += 1 }))
        detached("/tmp/plan.md", 5, 8)
        #expect(externalCalls.count == 1)
        #expect(externalCalls.last?.0 == "/tmp/plan.md")
        #expect(externalCalls.last?.1 == 5)
        #expect(beeps == 0)

        detached("/tmp/missing.md", nil, nil)
        #expect(externalCalls.count == 2)
        #expect(beeps == 1)
    }

    @Test @MainActor func btwTranscriptHostMountsAnsweredThreadWhileClippedOffscreen() throws {
        let aside = try #require(AsideState(json: Self.stateJSON([
            "question": "Why did the build fail?",
            "answer": "Because `visibleRect` was empty while the `/btw` card slid in inside a clipped container.",
        ])))
        let items = BtwThread.items(for: [aside], docked: false)
        #expect(items.count >= 2)

        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let host = BtwTranscriptHostView(typography: .shared, theme: theme)
        // Exact sequence performed by `BtwTranscriptRepresentable.makeNSView`:
        // items are applied while frame is still `.zero`.
        host.scrollView.transcriptDocumentView.setItems(items, pinToBottom: true)

        // Mount off-screen inside a clipped container (matching `.transition(.move(edge: .trailing))`
        // + `.clipped()` in `InspectorSplit` when clicking the `/btw` pill).
        let clipAncestor = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 600))
        clipAncestor.clipsToBounds = true
        host.frame = CGRect(x: 440, y: 0, width: 420, height: 600)
        clipAncestor.addSubview(host)
        clipAncestor.layoutSubtreeIfNeeded()

        let doc = host.scrollView.transcriptDocumentView
        #expect(doc.visibleRect.isEmpty)
        #expect(!doc.pcodeClipViewportRect.isEmpty)
        #expect(doc.subviews.count >= 2)
    }
}

/// Collects events delivered on the main queue.
private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AsideObserver.Event] = []
    func append(_ event: AsideObserver.Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }
    var all: [AsideObserver.Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

/// A one-connection Unix socket server: reads the hello line, writes `lines`, closes.
private final class FakeHost: @unchecked Sendable {
    private let fd: Int32
    private let path: String
    private let lock = NSLock()
    private var helloLine = ""
    var hello: String {
        lock.lock()
        defer { lock.unlock() }
        return helloLine
    }

    init(path: String, lines: [String]) throws {
        self.path = path
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
            raw[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else { throw POSIXError(.EADDRINUSE) }
        let listener = fd
        Thread { [self] in
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(client, &buffer, buffer.count)
            lock.lock()
            helloLine = count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
            lock.unlock()
            let payload = lines.map { $0 + "\n" }.joined()
            _ = payload.withCString { write(client, $0, strlen($0)) }
            Darwin.close(client)
        }.start()
    }

    func close() {
        Darwin.close(fd)
        unlink(path)
    }
}
