import AppKit
import AVKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// Hard rule: answer text on screen never moves up because a row above it shrank on its own.
extension TranscriptTests {
    @Test @MainActor func finalStepFoldsBeforeProseAndKeepsItsHeight() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.groupTools = true
        doc.foldsFinishedWork = true
        doc.foldsThoughts = true
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Check", isSide: false, runID: "r"), reveal: false)
        for n in 1...2 {
            reducer.apply(.thinking(text: "Step \(n)", elapsedSeconds: 1), reveal: false)
            doc.upsertItem(TranscriptItem(id: "call-\(n)", payload: .tool(PeekToolCall(
                id: n, name: "shell", detail: "make", failed: false, elapsedSeconds: 1,
                command: "make", output: "", isRunning: false, startedAt: nil), isExpanded: false)))
        }
        reducer.apply(.message(markdown: "All done."), reveal: false)
        let summary = try #require(doc.items.first(where: EarlierSteps.isRow))
        guard case .toolGroup(let group) = summary.payload else { Issue.record("No summary"); return }
        #expect(group.section?.title == "2 steps")
        #expect(group.totalCount == 2)
        func answerY() throws -> CGFloat {
            let index = try #require(doc.items.firstIndex { $0.kind == .prose })
            return doc.layoutEngine.entries[index].yOffset
        }
        let y = try answerY()
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        #expect(doc.items.contains { $0.id.hasPrefix(TurnWork.idPrefix) })
        #expect(try answerY() == y)
    }

    @MainActor private static func stabilityDoc() -> (TranscriptScrollView, TranscriptDocumentView) {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.scrollerStyle = .overlay
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.demoteNotes = false
        // Its default is the preference of whoever runs the tests.
        doc.showThinking = true
        doc.cardHolds.minimumLiveCardSeconds = 0
        return (scrollView, doc)
    }

    @Test @MainActor func forgottenDrawingFenceSettlesBeforeItsProse() throws {
        let drawing = "<svg><box>Start</box></svg>"
        let source = "```svg\n" + drawing + "\n\n### Next\n\nKeep going."
        let copy = TranscriptMarkdown.copyableSnippets(from: source)
        #expect(copy.response == source)
        #expect(copy.snippets == [CopySnippet(kind: .code(language: "svg"), text: drawing)])
        let settler = MarkdownSettler()
        for ch in source { #expect(settler.append(String(ch)).isEmpty) }
        #expect(settler.finish().count == 3)
        #expect(TranscriptMarkdown.parseBlocks(source + "\n```").count == 1)
        #expect(TranscriptMarkdown.parseBlocks(source, recoverDrawing: false).count == 1)
        for pinned in [true, false] {
            let (scroll, doc) = Self.stabilityDoc()
            defer { withExtendedLifetime(scroll) {} }
            doc.beginStreamingTurn(prompt: "What happens?")
            doc.beginStreamingMessage(id: "answer")
            doc.appendStreamingDelta(String(repeating: "Earlier.\n\n", count: 26), reveal: false)
            if !pinned { doc.handleWillStartLiveScroll(); scroll.contentView.scroll(to: .zero) }
            doc.appendStreamingDelta(source + "\n")
            #expect(!doc.items.contains { $0.plainText == "Keep going." })
            doc.finishStreamingMessage(reveal: false)
            let row = try #require(doc.items.firstIndex { $0.plainText == "Keep going." })
            #expect(doc.items[row - 2].figure != nil)
            let y = doc.layoutEngine.entries[row].yOffset
            scroll.layoutSubtreeIfNeeded()
            #expect(doc.layoutEngine.entries[row].yOffset == y)
            if !pinned { doc.handleDidEndLiveScroll() }
        }
    }

    @Test @MainActor func inlineQuestionKeepsItsPlaceAndReplaysBatches() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        var call = PeekToolCall(id: 1, name: "ask_user", detail: "", failed: false, elapsedSeconds: 1, command: "")
        call.questions = try #require(InlineQuestions.decode(#"{"questions":[{"question":"Save?"},{"question":"Where?"}]}"#))
        let question = TranscriptItem(id: "call-q", payload: .tool(call, isExpanded: false))
        let context = Self.prose("context", "The cache is currently in memory.")
        let answer = Self.prose("answer", "The other change is installed.")
        let replies = [AnsweredQuestion(question: "Save?", picked: ["Yes"]), AnsweredQuestion(question: "Where?", typed: "Disk")]
        let prompts = replies.enumerated().map { i, reply in
            TranscriptItem(id: "reply-\(i)", payload: .prompt(label: "", text: AnsweredQuestion.format([reply]), isSide: false))
        }
        let rows = [context, question, answer] + prompts
        let projection = ToolGrouper.project(rawItems: rows, groupTools: true, expandedGroupIDs: [], absorbPulses: [:], demoteNotes: true)
        #expect(projection.items.map(\.id) == rows.map(\.id))
        #expect(ToolGrouper.Projection.staysOutOfFolds(question))
        doc.setItems(rows, pinToBottom: true)
        let card = try #require(doc.mountedRow(forItemID: question.id) as? InlineQuestionRow)
        #expect(card.frame.height > 32)
        #expect(doc.answers(after: 1) == replies)
        #expect(doc.hasQuestionNote("Question: Save?\n1. Yes"))
        #expect(!doc.hasQuestionNote("Question: Something else?"))
        let top = doc.layoutEngine.entries[2].yOffset
        doc.resizeQuestion(question.id, reader: false)
        #expect(doc.layoutEngine.entries[2].yOffset == top)
    }

    @Test @MainActor func answerImageReservesSpaceThroughDecodeAndReuse() async throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("icon orders.png")
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 482, pixelsHigh: 288, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        doc.pathLinkBaseDirectoriesProvider = { [folder.path] }
        doc.setItems([Self.prose("mockup", "![Three layouts](icon%20orders.png)"),
                      Self.prose("answer", "Use the middle one.")], pinToBottom: true)
        let row = try #require(doc.mountedRow(forItemID: "mockup") as? ProseRowView)
        let button = try #require(row.imageButtons.first)
        #expect(button.file.path == file.path)
        // The image stands in for its alt text, at its own size and level with the prose.
        #expect(row.textView.isHidden)
        #expect(button.frame == CGRect(x: ProseRowView.textInsetX, y: ProseRowView.textInsetY,
                                       width: 482, height: 288))
        #expect(row.frame.height == 288 + ProseRowView.textInsetY * 2)
        #expect(doc.plainTextForCopy(at: 0) == "Three layouts (icon orders.png)")
        #expect(row.selectionOffset(at: CGPoint(x: 40, y: 100)) == nil)
        let before = doc.layoutEngine.entries[1].yOffset
        for _ in 0..<200 where !button.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        #expect(button.image != nil)
        #expect(doc.layoutEngine.entries[1].yOffset == before)
        #expect(doc.rowAccessibilityActions(at: 0).map(\.name).contains("Enlarge icon orders.png"))
        doc.setItems([Self.prose("missing", "![Lost sketch](gone.png)")], pinToBottom: true)
        let missing = try #require(doc.mountedRow(forItemID: "missing") as? ProseRowView)
        #expect(!missing.textView.isHidden)
        #expect(missing.frame.height < 80)
        #expect(missing.imageButtons.first?.title.contains("gone.png") == true)
        // The file turning up later, or the first one changing shape, moves nothing already shown.
        let missingHeight = missing.frame.height
        try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent("gone.png"))
        doc.setItems([Self.prose("other", "Text")], pinToBottom: true)
        doc.setItems([Self.prose("missing", "![Lost sketch](gone.png)"), Self.prose("later", "![Found](gone.png)")],
                     pinToBottom: true)
        #expect(doc.mountedRow(forItemID: "missing")?.frame.height == missingHeight)
        #expect(doc.mountedRow(forItemID: "later")?.frame.height == 288 + ProseRowView.textInsetY * 2)
        doc.setItems([Self.prose("linked", "[![Demo](gone.png)](https://example.org)")], pinToBottom: true)
        let linked = try #require(doc.mountedRow(forItemID: "linked") as? ProseRowView)
        #expect(!linked.textView.isHidden && linked.imageButtons.count == 1)
        doc.setItems([Self.prose("other", "No illustration")], pinToBottom: true)
        #expect(button.superview == nil)
        #expect(row.imageButtons.isEmpty)
    }

    /// The done button is only under the latest answer, and coming, changing or going on its own
    /// never changes a row's height, however long the answer's last line is.
    @Test @MainActor func theDoneButtonNeverMovesTheAnswer() throws {
        let (scroll, doc) = Self.stabilityDoc()
        func answer(_ id: String, _ text: String) -> TranscriptItem {
            TranscriptItem(
                id: id,
                payload: .prose(
                    markdown: text, referenceDefinitions: "", copyMarkdown: text, showCopyButton: true),
                spacingAfter: 10)
        }
        for length in stride(from: 1, through: 60, by: 1) {
            let text = String(repeating: "ab ", count: length)
            doc.doneAction = nil
            doc.setItems([answer("first-\(length)", text), answer("last-\(length)", text)], pinToBottom: true)
            let first = try #require(doc.mountedRow(forItemID: "first-\(length)") as? ProseRowView)
            let last = try #require(doc.mountedRow(forItemID: "last-\(length)") as? ProseRowView)
            #expect(last.done.button.isHidden)
            let height = last.frame.height, copy = last.copyButton.frame
            for action in [DoneAction.markDone, .reopen, nil] {
                doc.doneAction = action
                #expect(first.done.button.isHidden)
                #expect(last.done.button.isHidden == (action == nil))
                #expect(last.frame.height == height, "\(length) words")
                #expect(last.copyButton.frame == copy)
            }
        }

        // A later answer takes it over without the session's state changing.
        doc.setItems([answer("one", "First.")], pinToBottom: true)
        doc.doneAction = .markDone
        let one = try #require(doc.mountedRow(forItemID: "one") as? ProseRowView)
        #expect(!one.done.button.isHidden)
        doc.setItems([answer("one", "First."), answer("two", "Second.")], pinToBottom: true)
        let two = try #require(doc.mountedRow(forItemID: "two") as? ProseRowView)
        #expect(one.done.button.isHidden && !two.done.button.isHidden)

        var pressed: [DoneAction] = []
        doc.doneSync.onDone = { pressed.append($0) }
        let button = two.done.button
        let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: doc.superview)
        #expect(doc.hitTest(center) === button)
        button.performClick(nil)
        #expect(pressed == [.markDone])
        #expect(doc.rowAccessibilityActions(at: 1).map(\.name).contains("Mark Done"))
        withExtendedLifetime(scroll) {}
    }

    /// The sidebar can hear that a turn ended before the transcript does.
    @Test @MainActor func theDoneButtonWaitsForTheTurnToEnd() throws {
        let (scroll, doc) = Self.stabilityDoc()
        doc.setTurnLive(true) { _ in NSView() }
        doc.beginStreamingTurn(prompt: "Go", isSide: false, turnID: "t1", forcePin: true, reveal: false)
        doc.beginStreamingMessage(id: "m1")
        doc.appendStreamingDelta("All done.", reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)
        doc.doneAction = .markDone
        func buttons() -> [NSButton] {
            doc.subviews.compactMap { ($0 as? ProseRowView)?.done.button }.filter { !$0.isHidden }
        }
        #expect(buttons().isEmpty)
        doc.setTurnLive(false) { _ in NSView() }
        #expect(buttons().count == 1)
        withExtendedLifetime(scroll) {}
    }

    /// A clip's controls sit under its picture, in room the row holds from the start.
    @Test @MainActor func playingAClipNeverMovesTheAnswerUnderIt() async throws {
        let (scroll, doc) = Self.stabilityDoc()
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.contentView = nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A phone's shape: 864 x 1880 pixels.
        try await TestClip.write(to: folder.appendingPathComponent("phone.mp4"), width: 400, height: 860)
        doc.pathLinkBaseDirectoriesProvider = { [folder.path] }
        doc.setItems([Self.prose("clip", "![Demo](phone.mp4)"), Self.prose("answer", "That is the sign-up form.")],
                     pinToBottom: true)
        let row = try #require(doc.mountedRow(forItemID: "clip") as? ProseRowView)
        let button = try #require(row.imageButtons.first)
        let bar = try #require(button.bar)
        #expect(button.frame.height == MarkdownImage.maxHeight + MediaPlayerBar.height)
        for _ in 0..<300 where !button.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        doc.layoutSubtreeIfNeeded()
        let places = { (doc.layoutEngine.entries.map(\.yOffset), row.frame, scroll.contentView.bounds.origin) }
        let before = places()

        bar.playButton.performClick(nil)
        let player = try #require(button.player)
        player.isMuted = true
        button.layoutSubtreeIfNeeded()
        let picture = try #require(button.subviews.first { $0 is AnswerPlayerView } as? AnswerPlayerView)
        #expect(picture.controlsStyle == .none)
        #expect(!picture.frame.intersects(bar.frame))
        #expect(bar.frame.minY == picture.frame.maxY && bar.frame.maxY == button.bounds.maxY)
        #expect(picture.frame.height == MarkdownImage.maxHeight)
        #expect(places() == before)
        // The transcript hands the pointer to the bar and its controls, not to the button around them.
        for _ in 0..<300 where !bar.position.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        bar.layoutSubtreeIfNeeded()
        func hit(_ point: CGPoint) -> NSView? {
            doc.hitTest(doc.superview!.convert(bar.convert(point, to: nil), from: nil))
        }
        let slider = bar.position
        #expect(hit(CGPoint(x: slider.frame.midX, y: slider.frame.midY)) === slider)
        #expect(hit(CGPoint(x: 2, y: 2)) === bar)
        #expect(hit(CGPoint(x: bar.playButton.frame.midX, y: bar.playButton.frame.midY)) === bar.playButton)
        // Dragging it moves the clip, which was playing faster and goes on like that.
        player.rate = 1.5
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        scroll.layoutSubtreeIfNeeded()
        func mouse(_ type: NSEvent.EventType, at fraction: CGFloat) {
            window.sendMouse(type, at: slider.convert(
                CGPoint(x: slider.bounds.width * fraction, y: slider.bounds.midY), to: nil))
        }
        mouse(.leftMouseDown, at: 0.1)
        mouse(.leftMouseDragged, at: 0.4)
        #expect(slider.isDragging && player.rate == 0)
        mouse(.leftMouseDragged, at: 0.8)
        // It waits there while the button is down, so playing on can't be what got it there.
        for _ in 0..<200 where abs(player.currentTime().seconds - 2.4) > 0.3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(abs(player.currentTime().seconds - 2.4) <= 0.3 && player.rate == 0)
        // The knob's middle is under the pointer, and it can't go past the ends.
        #expect(slider.doubleValue > 0.75 && slider.doubleValue < 0.95)
        mouse(.leftMouseUp, at: 0.8)
        #expect(!slider.isDragging && player.rate == 1.5)
        #expect(places() == before)
        // Turned all the way down, one press brings the sound back.
        player.volume = 0
        player.isMuted = false
        bar.toggleMuted()
        #expect(player.volume == 1 && !player.isMuted)
        bar.toggleMuted()
        #expect(player.isMuted)

        // The same button pauses it, and the picture is still there to play on from.
        for _ in 0..<200 where player.rate == 0 { try await Task.sleep(for: .milliseconds(10)) }
        bar.playButton.performClick(nil)
        #expect(player.rate == 0 && button.player === player)
        #expect(places() == before)
        // Taken away by the large view, the still comes back in the same room.
        #expect(button.openLarge())
        defer { WorkspacePreview.dismissActive(in: window) }
        button.layoutSubtreeIfNeeded()
        #expect(button.player == nil && bar.player == nil)
        #expect(places() == before)
    }

    @Test @MainActor func answerImagesKeepLocalPathsAndLinkRemoteWithoutFetching() async throws {
        func render(_ markdown: String) -> NSAttributedString {
            TranscriptMarkdown.attributedString(forProse: markdown, typography: Typography.shared.snapshot,
                theme: .make(background: .black, foreground: .white))
        }
        let local = render("![Layouts](/tmp/orders.png) ![][ref]\n\n[ref]: file:///tmp/a%20b.png")
        #expect(MarkdownImage.files(in: local, directory: nil).map(\.path) == ["/tmp/orders.png", "/tmp/a b.png"])
        let remote = render("![Example](https://example.org/icon.png)")
        #expect((remote.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString == "https://example.org/icon.png")
        #expect(MarkdownImage.files(in: remote, directory: "/tmp").isEmpty)
        for source in ["//host/a.png", "file://host/a.png", "data:image/png;base64,abc", "javascript:alert(1)", "%2F%2Fhost/a.png"] {
            #expect(MarkdownImage.localPath(source) == nil)
        }
        let literal = render("`![Example](/tmp/orders.png)`")
        #expect(MarkdownImage.files(in: literal, directory: "/tmp").isEmpty)
        #expect(TranscriptMarkdown.localImageCount("`![](/tmp/a.png)` ![](https://example.org/b.png)",
                                                       referenceDefinitions: "") == 0)
        let blocks = TranscriptMarkdown.parseBlocks("| Plan |\n| --- |\n| ![Layout](/tmp/mockup.png) |")
        guard case .table(let table) = blocks.first else { Issue.record("Expected a table"); return }
        #expect(table.plainText.contains("/tmp/mockup.png"))
        #expect(table.rows[0][0].markdown.contains("/tmp/mockup.png"))
        let missing = MarkdownImageButton(preview: .init(file: FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).png"), extent: .unavailable))
        #expect(missing.image == nil && missing.isEnabled && missing.title.contains(missing.file.path))
    }

    @Test @MainActor func answerImagesFitTheColumnAndStandWhereTheyWereWritten() {
        func size(_ width: CGFloat, _ height: CGFloat, in column: CGFloat) -> CGSize {
            MarkdownImage.Preview(file: URL(fileURLWithPath: "/a.png"),
                extent: .size(CGSize(width: width, height: height))).size(fitting: column)
        }
        #expect(size(100, 50, in: 600) == CGSize(width: 100, height: 50))
        #expect(size(1200, 600, in: 600) == CGSize(width: 600, height: 300))
        #expect(size(1000, 2100, in: 600) == CGSize(width: 200, height: 420))
        func rows(_ markdown: String) -> [String] {
            TranscriptMarkdown.parseBlocks(markdown).map {
                if case .prose(let markdown, _, _, _) = $0 { markdown } else { "?" }
            }
        }
        #expect(rows("**Before**\n![a](/a.png)\\\n**After**\n![b](/b.png)")
            == ["**Before**", "![a](/a.png)", "**After**", "![b](/b.png)"])
        for whole in ["See ![a](/a.png) here\nand on", "One\n![a](https://example.org/a.png)", "**One\n![a](/a.png)**", "`code\n![a](/a.png)\nspan`",
                      "![a](/a.png)\n2. Second"] {
            #expect(rows(whole) == [whole])
        }
        #expect(MarkdownDraft.stablePrefix(of: "1. One\n   ![a](/a.png)\n2. Two th") == "1. One\n   ![a](/a.png)\n2. Two")
        #expect(MarkdownDraft.stablePrefix(of: "**Before** it\n![a](/a.png)\nAfter th") == "**Before** it")
    }

    @Test @MainActor func sidebarPeekPreservesAnswerHeightThroughSlide() throws {
        let (scroll, doc) = Self.stabilityDoc()
        let typography = Typography.shared.snapshot
        let target = PeekTarget(sessionID: "saved", title: "Saved", subtitle: nil, directory: "/tmp",
                                     turnsHint: nil, updatedDate: nil, isOpen: false, paneID: nil, info: nil)
        // Room for the drawer beside the conversation; without it nothing moves.
        for spare: CGFloat in [700, 480] {
            let width = TranscriptDocumentView.readingMeasures(for: typography).prose + spare
            let placement = PeekPlacement.sidebar(target: target, totalWidth: width, trailingReserve: 0,
                                                         canSplit: true, canCover: true, typography: typography)
            let reserved = placement.leadingReserve
            #expect(reserved > 0)
            func resize(_ width: CGFloat) {
                scroll.frame.size.width = width
                scroll.layoutSubtreeIfNeeded()
            }
            resize(width)
            let paragraph = String(repeating: "A paragraph of text that wraps across several lines. ", count: 12)
            doc.setItems([Self.prose("answer", paragraph)], pinToBottom: true)
            let height = try #require(doc.mountedRow(forItemID: "answer")).frame.height
            for progress: CGFloat in [0.5, 1, 0.5, 0] {
                resize(width - reserved * progress)
                let row = try #require(doc.mountedRow(forItemID: "answer"))
                #expect(row.frame.height == height)
            }
        }
    }

    @Test @MainActor func workerLifecycleNeverReservesTranscriptSpace() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "worker-height")
        let store = pane.agentsStore
        let size = AgentOverviewSize(height: 480, shell: false, fraction: 0.5)
        let host = NSHostingView(rootView: ActiveAgentsPaneLayer(pane: pane, selectedID: nil,
            theme: .make(background: .black, foreground: .white)) {
                Color.clear.frame(width: 600, height: 400)
            })
        let initial = host.fittingSize
        for event: HostEvent in [
            .turnStarted(prompt: "Review", isSide: false, runID: "one"),
            .toolStarted(callID: "a", parentCallID: "", name: "delegate_task", detail: "Review", command: "", purpose: "Review"),
            .workerStatus(callID: "a", workerID: "w1", question: "Ready?", answered: nil, status: "waiting"),
            .turnEnded(status: .complete),
            .turnStarted(prompt: "Next", isSide: false, runID: "two")
        ] {
            store.apply(event)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize == initial)
            #expect(size.visibleHeight(store.overview.mode) == 0)
        }
    }

    @Test @MainActor func relayLinksSurviveReplayAndDoNotFoldOrMoveTheAnswer() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        let journal = #"""
        {"kind":"turn_started","prompt":"Try **this**.","run_id":"r","source":"side:thread-7"}
        {"kind":"steering","prompt":"Keep it.","run_id":"r","source":"conductor:sender_2"}
        """#
        let prompts = TranscriptItem.flatten(turns: TranscriptLoader.parseTranscript(Data(journal.utf8)))
            .filter { $0.kind == .prompt }
        #expect(prompts.count == 2)
        #expect(prompts.first?.fromSide == true)
        #expect(PromptOrigin("side:../wrong").id.isEmpty)
        #expect(PromptOrigin("conductor").id.isEmpty)
        var opened: [String] = []
        doc.onOpenEvent = { source, target, _ in opened.append(source + ":" + target) }
        doc.setItems(prompts + [Self.prose("answer", "Done")], pinToBottom: true)
        let initial = try #require(doc.layoutEngine.entries.last?.yOffset)
        for item in prompts {
            let row = try #require(doc.mountedRow(forItemID: item.id) as? PromptRowView)
            #expect(row.textView.frame.minX == PromptRowView.pillPadX)
            #expect(row.textView.frame.maxX <= PromptRowView.maxPillWidth(rowWidth: row.bounds.width))
            #expect(!row.eventAction.isHidden && !row.eventDisclosure.isHidden)
            #expect(!row.eventAction.frame.intersects(row.eventDisclosure.frame))
            let point = CGPoint(x: row.eventAction.bounds.midX, y: row.eventAction.bounds.midY)
            #expect(doc.hitTest(row.eventAction.convert(point, to: doc.superview)) === row.eventAction)
            row.eventAction.performClick(nil)
            #expect(doc.layoutEngine.entries.last?.yOffset == initial)
            #expect(!row.textView.isHidden)
            row.eventDisclosure.performClick(nil)
            #expect(row.textView.isHidden)
            #expect(!row.eventAction.isHidden)
            doc.toggleEvent(id: item.id)
            #expect(doc.layoutEngine.entries.last?.yOffset == initial)
        }
        #expect(opened == ["side:thread-7", "conductor:sender_2"])
    }

    @Test @MainActor func automatedCardsKeepTheirHeightUntilReaderExpands() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        let text = "[j7] Run tests → exit 0 after 2s. Read its output with job_output(\"j7\")."
        func prompt(_ id: String, source: String, main: Bool = false) -> TranscriptItem {
            TranscriptItem(id: id, payload: .prompt(label: "", text: text, isSide: false), isMainTurnPrompt: main, promptSource: source)
        }
        var opened = ""
        doc.onOpenEvent = { source, target, _ in opened = source + ":" + target }
        let job = prompt("job", source: "job")
        let human = prompt("human", source: "", main: true)
        doc.setItems([job, human, Self.prose("answer", "Done")], pinToBottom: true)
        let row = try #require(doc.mountedRow(forItemID: "job") as? PromptRowView)
        #expect(!row.eventDisclosure.isHidden && row.textView.isHidden)
        #expect(human.eventCard == nil)
        #expect(!doc.isFullBleedBand(job))
        row.eventAction.performClick(nil)
        #expect(opened == "job:j7")
        let initial = doc.layoutEngine.entries[2].yOffset
        doc.upsertItem(Self.prose("next", "Another answer"), reveal: false)
        #expect(doc.layoutEngine.entries[2].yOffset == initial)
        row.eventDisclosure.performClick(nil)
        #expect(doc.layoutEngine.entries[2].yOffset > initial)
        doc.toggleEvent(id: "job")
        #expect(doc.layoutEngine.entries[2].yOffset == initial)
        doc.setItems([job, prompt("other", source: "job"), human], pinToBottom: true)
        #expect(doc.items.map(\.id) == ["events-job", "human"])
        doc.toggleEvent(id: "events-job")
        #expect(doc.items.map(\.id) == ["events-job", "job", "other", "human"])
        doc.setItems([prompt("wake", source: "job", main: true), job, human], pinToBottom: true)
        doc.reconcilePromptTurnIDs(["first", "second"])
        #expect(doc.items.compactMap(\.turnID) == ["first", "second"])
    }

    @Test @MainActor func workerMessagesStayOneLineAndLinkToTheExactExchange() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        var opened: [String] = []
        doc.onOpenEvent = { _, worker, message in opened.append(worker + "/" + (message ?? "")) }
        let prompts = ["worker_question", "worker_message"].map { source in
            TranscriptItem(id: "call-" + source, payload: .prompt(label: "", text: "w3\nFirst line\nSecond line", isSide: false),
                           isMainTurnPrompt: false, promptSource: source)
        }
        doc.setItems(prompts + [Self.prose("answer", "Done")], pinToBottom: true)
        let initial = doc.layoutEngine.entries.last?.yOffset
        for item in prompts {
            let row = try #require(doc.mountedRow(forItemID: item.id) as? PromptRowView)
            #expect(row.frame.height == ToolRowHeader.height && row.textView.isHidden)
            #expect(row.threadLabel.stringValue.hasSuffix("First line"))
            #expect(row.eventAction.isHidden && row.isThreadLink)
            row.setHovered(true)
            #expect(row.threadLabel.attributedStringValue.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int == 1)
            let point = CGPoint(x: row.bounds.midX, y: row.bounds.midY)
            #expect(doc.hitTest(row.convert(point, to: doc.superview)) === row.eventDisclosure)
            let click = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown, location: row.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let copy = try #require(doc.menu(for: click)?.item(withTitle: "Copy Message"))
            #expect(copy.representedObject as? String == "First line\nSecond line")
            row.eventDisclosure.performClick(nil)
            doc.toggleExpansionForAccessibility(id: item.id)
            #expect(!doc.eventIsExpanded(item) && doc.layoutEngine.entries.last?.yOffset == initial)
        }
        #expect(opened == ["w3/tool:worker_question", "w3/tool:worker_question",
                           "w3/tool:worker_message", "w3/tool:worker_message"])
    }

    @MainActor private static func rightClick(on row: NSView) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test @MainActor func subAgentRowsOpenBelowInsteadOfExpanding() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        let result = "---\nworker_id: w4\n---\n\n## Summary\n\nUse **one** gradient."
        var opened: [String] = []
        var known = true
        doc.onToggleAgentCard = { opened.append($0); return known }
        doc.groupTools = true
        let call = PeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · Advise on SVG → Completed", failed: false,
            elapsedSeconds: 5, command: "", output: result,
            workerPrompt: WorkerPrompt.report(name: "delegate_task", result: result))
        let answer = Self.prose("answer", "Done")
        // The report shows on its row.
        doc.setItems([TranscriptItem(id: "call-a", payload: .tool(call, isExpanded: false)), answer], pinToBottom: true)
        #expect(doc.items.map(\.id) == ["call-a", "answer"])
        #expect((doc.mountedRow(forItemID: "call-a") as? ToolCardView)?.textView.textContentStorage.attributedString?.string
            == "Advise on SVG  Use one gradient.")
        #expect(doc.menu(for: try Self.rightClick(on: try #require(doc.mountedRow(forItemID: "call-a"))))?
            .item(withTitle: "Copy Message")?.representedObject as? String == "\n## Summary\n\nUse **one** gradient.".trimmingCharacters(in: .newlines))
        let row = try #require(doc.mountedRow(forItemID: "call-a") as? ToolCardView)
        let height = doc.layoutEngine.totalHeight
        #expect(row.peekAnchorRect == nil && row.inspectButton.isHidden && !row.headerTapButton.isHidden)
        row.setHovered(true)
        #expect(!row.glyphView.showsChevron)

        for y in [12, row.frame.height - 12] {
            let point = row.convert(CGPoint(x: ToolRowHeader.textX + 20, y: y), to: doc.superview)
            #expect(doc.hitTest(point) === row.headerTapButton)
        }
        row.headerTapButton.performClick(nil)
        #expect(opened == ["a"])
        #expect(doc.layoutEngine.totalHeight == height && !doc.isItemExpanded(id: "call-a"))

        #expect(doc.accessibilityMetadata(for: doc.items[0]).label.contains("card closed"))

        // A worker the split knows nothing about still shows what the row has.
        known = false
        row.headerTapButton.performClick(nil)
        #expect(doc.isItemExpanded(id: "call-a"))
    }

    @Test func aHandedBackAppIsNotTheUsersPrompt() throws {
        let card = try #require(TranscriptEventCard(source: "handback", text: "[pcode] The user handed the apps back."))
        #expect(card.title == "App handed back" && card.preview.isEmpty && !card.expanded)
        #expect(ConversationTree.isAutomatic(source: "handback") && !ConversationTree.isAutomatic(source: ""))
    }

    @Test func jobCardsNameAnExitCodeWithoutCallingItAFailure() throws {
        func card(_ text: String) throws -> TranscriptEventCard {
            let card = try #require(TranscriptEventCard(source: "job", text: text))
            #expect(card.neutral && card.role == nil && !card.expanded)
            return card
        }
        let passed = try card("[j1] Tests → exit 0 after 1s.")
        let nonZero = try card("[j2] Watch CI → exit 1 after 5s. Read all of its output with job_output(\"j2\").\nError")
        #expect(nonZero.title == "Job finished" && nonZero.title == passed.title && nonZero.symbol == passed.symbol)
        #expect(nonZero.quiet && nonZero.preview == "exit 1 after 5s · Watch CI")
        #expect(nonZero.spokenOutcome.contains("exit 1"))
        #expect(try card("[j5] Get logs. Read errors → exit 1 after 2s.").preview == "exit 1 after 2s · Get logs. Read errors")

        let mixed = try card("[j1] Tests → exit 0 after 1s.\n\n[j2] Build → exit 1 after 5s.\nError")
        #expect(mixed.quiet && mixed.target == "j2")
        #expect(mixed.title == "2 jobs finished · 1 non-zero exit")

        let stopped = try card("[j3] Serve → stopped after 5s.")
        #expect(!stopped.quiet && stopped.title == "Job stopped")
        // An arrow in the label isn't the outcome.
        #expect(try card("[j4] echo → exit 1 → exit 0 after 1s.").nonZeroExits == 0)
    }

    @Test @MainActor func nonZeroExitsRollUpAndAreCounted() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        func job(_ id: String, _ text: String) -> TranscriptItem {
            TranscriptItem(id: id, payload: .prompt(label: "", text: text, isSide: false), isMainTurnPrompt: false, promptSource: "job")
        }
        doc.setItems([job("a", "[j1] Tests → exit 0 after 1s.\n\n[j2] Lint → exit 0 after 1s."),
                      job("b", "[j3] Build → exit 2 after 5s.")], pinToBottom: true)
        #expect(doc.items.map(\.id) == ["events-a"])
        #expect(doc.items.first?.eventCard?.title == "3 jobs finished · 1 non-zero exit")
    }

    /// Streamed a few characters at a time, a title is set as one from its first word.
    @Test @MainActor func thinkingCaptionKeepsItsLookAndHeightWhileItArrives() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let typography = TypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let card = ThinkingCardView()
        let label = "Assessing section_delegation"
        for (text, streaming, shown) in [
            ("**Assessing", true, "Assessing"), ("**\(label)*", true, label), ("**\(label)", false, label), ("**\(label)**", true, label),
            ("**\(label)**\n", false, label), ("### \(label)", true, label), ("### \(label)", false, label),
        ] {
            let payload = ThinkingPayload(text: text, isStreaming: streaming)
            let body = ThinkingCardView.attributedText(for: payload, typography: typography, theme: theme)
            #expect(body.string == shown)
            let font = body.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            #expect(font == ToolRowHeader.labelFont(typography, weight: .medium))
            let height = card.configure(thinking: payload, attributedText: body, width: 400,
                                        typography: typography, theme: theme, selectedRange: nil)
            #expect(height == ThinkingCardView.captionTopPadding + typography.lineHeight(scale: ThinkingCardView.captionScale))
        }
    }

    /// A caption sits on the call it heads; a written-out thought keeps its gap, also when it
    /// opened with a title.
    @Test @MainActor func onlyThinkingCaptionsSitOnTheRowBelow() throws {
        let cases: [(String, CGFloat)] = [
            ("**Checking pins**", 0), ("Checking the pins.", 6), ("**Pins**\n\nChecking them.", 6),
        ]
        for (text, gap) in cases {
            let (scroll, doc) = Self.stabilityDoc()
            defer { withExtendedLifetime(scroll) {} }
            doc.groupTools = true
            let reducer = TranscriptEventReducer(documentView: doc)
            for character in text { reducer.apply(.thinkingDelta(String(character)), reveal: true) }
            reducer.apply(.thinking(text: text, elapsedSeconds: 1), reveal: true)
            let call = PeekToolCall(id: 1, name: "read_file", detail: "a.py", failed: false, elapsedSeconds: 1, command: "")
            doc.upsertItem(TranscriptItem(id: "call-1", payload: .tool(call, isExpanded: false), spacingAfter: 5), reveal: true)
            let thought = try #require(doc.items.first { $0.kind == .thinking })
            #expect(thought.spacingAfter == gap, "\(text)")
        }
    }

    @Test @MainActor func thinkingCaptionLeavesProseAndRichMarkdownAlone() {
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let typography = TypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        for text in ["Short prose.", "**Title**\n\nMore text.", "**One** and **two**", "**Check `file`**",
                     "**\(String(repeating: "word ", count: 24))done**"] {
            let body = ThinkingCardView.attributedText(for: ThinkingPayload(text: text), typography: typography, theme: theme)
            let expected = TranscriptMarkdown.attributedString(
                forProse: text, typography: typography, theme: ThinkingCardView.thinkingTheme(theme),
                scale: ThinkingCardView.bodyScale)
            #expect(body.isEqual(to: expected))
        }
        // Still arriving, only an open title counts as one.
        for text in ["Short prose", "**Title**\n\nMore", "**One** and", "**Check `fi"] {
            #expect(ThinkingPayload(text: text, isStreaming: true).caption == nil)
        }
    }

    @Test @MainActor func replacingHostHistoryNeverPublishesAnEmptyFrame() {
        let (scroll, doc) = Self.stabilityDoc()
        doc.setItems([Self.prose("old", "Already visible")], pinToBottom: true)
        var changes: [Bool] = []
        doc.onHasItemsChange = { changes.append($0) }
        doc.replaceHostHistory(showThinking: false) { target in
            target.upsertItem(Self.prose("new", "Replacement"), reveal: false)
            #expect(doc.items.map(\.id) == ["old"])
            #expect(scroll.transcriptDocumentView.reportedHasItems)
        }
        #expect(doc.items.map(\.id) == ["new"])
        #expect(changes.isEmpty)
        #expect(!doc.showThinking)
        TranscriptEventReducer(documentView: doc).loadHistory([])
        #expect(changes == [false])
    }

    private static func prose(_ id: String, _ text: String) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
    }

    /// A command the reader opened (`isExpanded: true`) whose settled result is shorter than
    /// what it streamed, so its row shrinks by itself. Collapsed, a command never changes height.
    private static func liveShell(running: Bool) -> PeekToolCall {
        PeekToolCall(
            id: 1, name: "shell", detail: "make test", failed: false,
            elapsedSeconds: running ? nil : 3, command: "make test",
            output: running ? "compiling a\ncompiling b\ncompiling c" : "ok", isRunning: running,
            startedAt: running ? Date(timeIntervalSinceNow: -60) : nil)
    }

    /// Where an item sits on screen (document offset minus the scroll origin).
    @MainActor private static func screenY(_ id: String, _ doc: TranscriptDocumentView, _ scrollView: TranscriptScrollView) -> CGFloat? {
        guard let idx = doc.indexOfItem(id: id) else { return nil }
        return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
    }

    @Test @MainActor func pinchAccumulatesSmallDeltasAndUsesTypographyLimits() {
        var pinch = TranscriptPinch()
        let first = pinch.update(size: 16, delta: 0.02, phase: .began)
        let next = pinch.update(size: first, delta: 0.02, phase: .changed)
        #expect(first == 16)
        #expect(next == 17)
        let cancelled = pinch.update(size: next, delta: 0, phase: .cancelled)
        #expect(cancelled == 16)
        let maximum = pinch.update(size: cancelled, delta: 1, phase: .began)
        #expect(maximum == Typography.maxSize)
        let minimum = pinch.update(size: maximum, delta: -0.9, phase: .began)
        #expect(minimum == Typography.minSize)
    }

    @Test @MainActor func smartMagnificationReadsWholeBlocksWithoutReflowingTheAnswer() throws {
        let (scroll, doc) = Self.stabilityDoc()
        let patch = (1...205).map { "+line \($0)" }.joined(separator: "\n")
        let diff = DiffPayload(callID: "edit", path: "test.swift", operation: "edit", patch: patch,
                                    added: 205, removed: 0, isPreview: false, truncated: false, depth: 0)
        doc.setItems([
            TranscriptItem(id: "chunk", payload: .codeBlock(
                language: nil, code: "second", fullCopyCode: "first\nsecond", showHeader: false, groupID: "fence")),
            TranscriptItem(id: "edit", payload: .diff(diff, isExpanded: false)),
            Self.prose("answer", "Below the changes"),
        ], pinToBottom: true)
        func center(_ id: String) throws -> CGPoint {
            let frame = try #require(doc.mountedRow(forItemID: id)?.frame)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        let before = try #require(Self.screenY("answer", doc, scroll))
        let codePoint = try center("chunk")
        let diffPoint = try center("edit")
        let prosePoint = try center("answer")
        #expect(doc.magnifiedBlock(at: codePoint)?.string == "first\nsecond")
        #expect(doc.magnifiedBlock(at: diffPoint)?.string == patch)
        #expect(doc.magnifiedBlock(at: prosePoint) == nil)
        #expect(Self.screenY("answer", doc, scroll) == before)
    }

    @Test @MainActor func quickLookStripsLineFragmentsAndRejectsRemoteOrMissingFiles() throws {
        let file = URL(fileURLWithPath: #filePath)
        let reference = try #require(URL(string: file.absoluteString + "#L12-L13"))
        #expect(WorkspacePreview.localFile(reference)?.path == file.path)
        let web = try #require(URL(string: "https://example.com/file.swift"))
        #expect(WorkspacePreview.localFile(web) == nil)
        #expect(WorkspacePreview.localFile(file.appendingPathComponent("missing")) == nil)
    }

    @Test @MainActor func recoveredDelegationFoldsOnlyIntoItsSuccessfulReplacement() {
        let retry = PeekToolCall(
            id: 1, name: "delegate_task", detail: "agent unavailable · Review settings → Retry requested · Missing role",
            failed: true, elapsedSeconds: 0.1, command: "")
        func rows(_ task: String, running: Bool = false, expanded: Bool = false, outcome: String = "Completed") -> [TranscriptItem] {
            let replacement = PeekToolCall(
                id: 2, name: "delegate_task", detail: "worker · \(task) → \(outcome)",
                failed: false, elapsedSeconds: 1, command: "", output: "Report", isRunning: running)
            return ToolGrouper.project(rawItems: [
                .init(id: "retry", payload: .tool(retry, isExpanded: false)),
                .init(id: "result", payload: .tool(replacement, isExpanded: expanded)),
            ], groupTools: true, expandedGroupIDs: [], absorbPulses: [:]).items
        }
        #expect(rows("Review settings").map(\.id) == ["result"])
        #expect(rows("Review settings", expanded: true).map(\.id) == ["result", "retry"])
        // Otherwise both are listed where they were handed out.
        for listed in [
            rows("Review settings", running: true), rows("Review settings", outcome: "Returned"), rows("Review code"),
        ] {
            guard case .toolGroup(let receipt)? = listed.first?.payload else { Issue.record("no receipt"); continue }
            #expect(receipt.isAgentReceipt && receipt.entries.map(\.id) == ["retry", "result"])
        }
    }

    @Test @MainActor func aSubAgentStoppedOnAQuestionSaysSoWithoutMovingAnything() throws {
        let (view, doc) = Self.stabilityDoc()
        doc.groupTools = true
        func agent(running: Bool) -> TranscriptItem {
            let call = PeekToolCall(
                id: 1, name: "delegate_task", detail: "worker · checking totals", failed: false,
                elapsedSeconds: running ? nil : 2, command: "", isRunning: running)
            return TranscriptItem(id: "call-a", payload: .tool(call, isExpanded: false))
        }
        func ask(running: Bool) throws -> TranscriptItem {
            var prompt = try #require(WorkerPrompt.started(
                name: "ask_parent", arguments: #"{"question":"Which currency?"}"#, parentWorkerID: "w1"))
            prompt.delegateCallID = "a"
            let call = PeekToolCall(
                id: 2, name: "ask_parent", detail: "", failed: false, elapsedSeconds: nil, command: "",
                isRunning: running, workerPrompt: prompt)
            return TranscriptItem(id: "call-q", payload: .tool(call, isExpanded: false), depth: 1)
        }
        func lines() -> String? {
            (doc.mountedRow(forItemID: "call-a") as? ToolCardView)?.textView.textContentStorage.attributedString?.string
        }
        doc.setItems([Self.prose("before", "Earlier"), agent(running: true), try ask(running: true),
                      Self.prose("answer", "Meanwhile")], pinToBottom: true)
        view.layoutSubtreeIfNeeded()
        let original = try #require(Self.screenY("answer", doc, view))
        let row = try #require(doc.mountedRow(forItemID: "call-a") as? ToolCardView)
        #expect(lines() == "Checking totals  Waiting for an answer")
        #expect(row.glyphView.status == .waiting)

        doc.groupTools = false
        view.layoutSubtreeIfNeeded()
        #expect(lines() == "Checking totals  Waiting for an answer")
        doc.groupTools = true
        view.layoutSubtreeIfNeeded()

        doc.upsertItem(try ask(running: false))
        view.layoutSubtreeIfNeeded()
        #expect(lines() == "Checking totals")
        #expect(row.glyphView.status == .running)
        doc.upsertItem(agent(running: false))
        view.layoutSubtreeIfNeeded()
        #expect(lines() == "Checking totals  Sub-agent completed")
        #expect(abs(try #require(Self.screenY("answer", doc, view)) - original) < 0.5)
    }

    @Test @MainActor func siblingAgentsSettleWithoutShiftingTheAnswer() throws {
        let (view, doc) = Self.stabilityDoc()
        doc.foldsFinishedWork = false
        doc.groupTools = true
        view.frame.size.width = 330
        func agent(_ id: Int, running: Bool, failed: Bool = false) -> TranscriptItem {
            let call = PeekToolCall(
                id: id, name: "delegate_task", detail: "worker · Reviewing changes \(id)",
                failed: failed, elapsedSeconds: running ? nil : 2, command: "", isRunning: running)
            return TranscriptItem(id: "agent-\(id)", payload: .tool(call, isExpanded: false))
        }
        doc.setItems([Self.prose("before", String(repeating: "Earlier work\n\n", count: 32))], pinToBottom: true)
        for id in 1...3 { doc.upsertItem(agent(id, running: true)) }
        doc.upsertItem(Self.prose("answer", "Here is the result."))
        doc.upsertItem(agent(4, running: true))
        view.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == ["before", "agents-agent-1", "answer", "agent-4"])
        #expect(doc.items[1].plainText == "Handed out 3 · Reviewing changes 1 · Reviewing changes 2 · Reviewing changes 3")
        let original = try #require(Self.screenY("answer", doc, view))
        for id in 1...3 {
            doc.upsertItem(agent(id, running: false, failed: id == 2))
            view.layoutSubtreeIfNeeded()
            let current = try #require(Self.screenY("answer", doc, view))
            #expect(abs(original - current) < 1)
        }
        #expect(doc.items[1].plainText == "Handed out 3 · ✓ Reviewing changes 1 · ✕ Reviewing changes 2 · ✓ Reviewing changes 3")
    }

    @Test @MainActor func streamingThumbTracksTheGlideAndReleasesOnManualScroll() throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let (view, doc) = Self.stabilityDoc()
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.scrollerStyle = .overlay
        view.layoutSubtreeIfNeeded()
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "answer")
        for i in 0..<50 { doc.appendStreamingDelta("Paragraph \(i).\n\n") }
        let thumb = try #require(view.verticalScroller)
        let clip = view.contentView
        view.reflectScrolledClipView(clip)
        let initial = thumb.knobProportion
        let cue = view.streamingThumb
        let initialPhase = cue.phase
        for _ in 0..<10 { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
        let moving = thumb.knobProportion
        #expect(moving < initial)
        #expect(!cue.isHidden)
        #expect(cue.phase != initialPhase)
        #expect(cue.frame.height > 0 && view.bounds.contains(cue.frame))
        #expect(cue.hitTest(cue.frame.origin) == nil)
        #expect(thumb.doubleValue == 1)
        let origin = clip.bounds.origin
        doc.handleWillStartLiveScroll()
        #expect(cue.isHidden)
        #expect(thumb.knobProportion < moving)
        #expect(thumb.doubleValue < 1)
        #expect(clip.bounds.origin == origin)
        doc.handleDidEndLiveScroll()
    }

    @Test @MainActor func idlePeekResumesOnExternalPrompt() {
        let (view, doc) = Self.stabilityDoc()
        view.pausePolicy = .peek
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "answer")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i).\n\n") }
        doc.finishStreamingMessage()
        doc.openPeek(running: false)
        view.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        doc.beginStreamingTurn(prompt: "Follow up", forcePin: false)
        #expect(doc.following.mode == .pinnedToBottom)
    }

    @Test @MainActor func livePeekFollowsWithoutFocusUntilTheReaderScrolls() {
        let (view, doc) = Self.stabilityDoc()
        doc.following.holdsAtAnswers = true
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "answer")
        for i in 0..<40 { doc.appendStreamingDelta("Paragraph \(i).\n\n") }
        #expect(doc.following.mode == .userScrolledUp) // automatic answer hold
        view.paneActivityProvider = { [weak view] in
            (view?.pausePolicy ?? .focus).evaluate(
                onScreen: true, isKeyWindow: true, hasAttachedSheet: false, focusInPane: false)
        }
        view.refreshPaneActiveState()
        #expect(!doc.isPaneActive)
        view.pausePolicy = .peek
        doc.openPeek(running: true)
        #expect(doc.isPaneActive)
        let start = view.contentView.bounds.minY
        doc.beginStreamingMessage(id: "next")
        for i in 0..<40 { doc.appendStreamingDelta("More \(i).\n\n") }
        #expect(doc.following.mode == .pinnedToBottom)
        #expect(view.contentView.bounds.minY > start)

        doc.handleWillStartLiveScroll()
        view.contentView.scroll(to: CGPoint(x: 0, y: start))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()
        doc.openPeek(running: true)
        doc.appendStreamingDelta("One more.\n\n")
        #expect(doc.following.mode == .userScrolledUp)
        #expect(abs(view.contentView.bounds.minY - start) < 0.5)
    }

    @Test @MainActor func hiddenActivityKeepsThinkingCurrentWithoutDrawingEachDelta() throws {
        let (view, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(view) {} }
        var onScreen = true
        view.paneActivityProvider = {
            .init(isActive: onScreen, isOnScreen: onScreen, isCovered: false)
        }
        view.refreshPaneActiveState()
        doc.showThinking = true
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "run"), reveal: true)
        reducer.apply(.toolStarted(callID: "bg", parentCallID: "", name: "shell", detail: "build",
                                   command: "make", purpose: "build"), reveal: false, isLive: true)
        reducer.apply(.toolSummary(callID: "bg", parentCallID: "", name: "shell",
                                   detail: "build · make → j1 · still running", command: "make",
                                   failed: false, elapsedSeconds: 0.01, error: "",
                                   result: "[j1 · running · pid 10 · 1ms]", isBackgroundJob: true), reveal: false)
        reducer.apply(.thinkingDelta("First"), reveal: true)
        let idx = try #require(doc.indexOfItem(id: "host-thinking-1"))
        let row = try #require(doc.mountedRow(forItemID: "host-thinking-1")?.primaryTextView)
        let before = row.textContentStorage.attributedString?.string
        #expect(before?.contains("First") == true)
        let oldHeight = doc.layoutEngine.entries[idx].height
        onScreen = false
        view.refreshPaneActiveState()
        for i in 1...30 {
            reducer.apply(.thinkingDelta(" new line \(i)\n"), reveal: true)
            doc.coalescingProjection {
                reducer.apply(.commandOutput(callID: "job:j1", command: "make", output: "step \(i)"),
                              reveal: true, isLive: true)
            }
        }
        let job = try #require(doc.indexOfItem(id: "call-bg"))
        guard case .tool(let call, _) = doc.items[job].payload else {
            Issue.record("Expected the watched job to stay mounted")
            return
        }
        #expect(call.output == "step 30")
        #expect(doc.items[idx].plainText.contains("line 30"))
        #expect(row.textContentStorage.attributedString?.string == before)
        #expect(doc.layoutEngine.entries[idx].height == oldHeight)
        #expect(!doc.isDisplayLinkRunningForTesting)

        onScreen = true
        view.refreshPaneActiveState()
        #expect(row.textContentStorage.attributedString?.string.contains("line 30") == true)
        #expect(doc.layoutEngine.entries[idx].height > oldHeight)
        #expect(doc.following.mode == .resumingDwell)
        #expect(!doc.reveals.isActive)

        // When the turn moves on while hidden, settle the thought before the answer lands.
        onScreen = false
        view.refreshPaneActiveState()
        reducer.apply(.thinkingDelta(" last line"), reveal: true)
        reducer.apply(.message(markdown: "Answer."), reveal: true)
        #expect(row.textContentStorage.attributedString?.string.contains("last line") == true)
        let height = doc.layoutEngine.entries[idx].height
        onScreen = true
        view.refreshPaneActiveState()
        #expect(doc.layoutEngine.entries[idx].height == height)
        #expect(doc.items.last?.plainText.contains("Answer.") == true)
    }

    @Test @MainActor func inactiveWindowBatchesOnlyStreamingThoughtLayout() async throws {
        let (view, doc) = Self.stabilityDoc()
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let monitor = WindowActivityMonitor.forWindow(window)
        defer { monitor.setStateForTesting(nil); window.close() }
        monitor.setStateForTesting(.inactiveVisible)
        window.contentView = view
        doc.findScope = .everything
        doc.showThinking = true
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "run"), reveal: true)
        reducer.apply(.thinkingDelta("First"), reveal: true)
        let idx = try #require(doc.indexOfItem(id: "host-thinking-1"))
        let row = try #require(doc.mountedRow(forItemID: "host-thinking-1")?.primaryTextView)
        func text() -> String? { row.textContentStorage.attributedString?.string }
        #expect(text() == "First")
        let first = doc.currentSearchIndex().entries[idx]
        doc.selectedRanges = [NSValue(range: NSRange(location: first.utf16Location, length: 5))]
        let initialLength = doc.stringLength()
        for _ in 0..<10 { reducer.apply(.thinkingDelta(" word"), reveal: true) }
        let thought = "First" + String(repeating: " word", count: 10)
        #expect(doc.items[idx].plainText == thought)
        // Find and Copy must see the latest model even before the delayed paint.
        #expect(doc.stringLength() == initialLength + 50)
        #expect(doc.plainTextForCopy(at: idx) == thought)
        #expect(doc.selectedPlainText() == "First")
        #expect(text() == "First")
        // A quiet stream still paints its most recent words without waiting for more input.
        for _ in 0..<100 where text() != thought { try await Task.sleep(for: .milliseconds(10)) }
        #expect(text() == thought)
        #expect(doc.selectedPlainText() == "First")
        doc.textSelection.select(nil)
        reducer.apply(.thinkingDelta(" last"), reveal: true)
        #expect(text() == thought)
        monitor.setStateForTesting(.active)
        #expect(text() == thought + " last")
        reducer.apply(.thinkingDelta(" live"), reveal: true)
        #expect(text() == thought + " last live")

        monitor.setStateForTesting(.inactiveVisible)
        reducer.apply(.thinkingDelta(" done"), reveal: true)
        reducer.apply(.message(markdown: "Answer."), reveal: true)
        #expect(text() == thought + " last live done")
        let answer = try #require(doc.items.last)
        #expect(answer.plainText.contains("Answer."))
        doc.scrollToBottomAndPin()
        let position = try #require(Self.screenY(answer.id, doc, view))
        // The cancelled paint must not move the answer or unpin it after settlement.
        try await Task.sleep(for: .milliseconds(150))
        #expect(doc.following.mode == .pinnedToBottom)
        #expect(abs(try #require(Self.screenY(answer.id, doc, view)) - position) < 0.5)
    }

    @Test @MainActor func showingActivityCatchesUpEvenWhenItCannotFollow() throws {
        let (view, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(view) {} }
        // With a side pane focused or an overlay partly covering it, the transcript is still
        // readable. Peek's result, in contrast, hides the entire transcript without unmounting it.
        view.paneActivityProvider = { .init(isActive: false, isOnScreen: true, isCovered: true) }
        view.refreshPaneActiveState()
        doc.showThinking = true
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "run"), reveal: true)
        reducer.apply(.thinkingDelta("First"), reveal: true)
        let row = try #require(doc.mountedRow(forItemID: "host-thinking-1")?.primaryTextView)
        view.isContentVisible = false
        view.refreshPaneActiveState()
        reducer.apply(.thinkingDelta(" second"), reveal: true)
        #expect(row.textContentStorage.attributedString?.string == "First")
        view.isContentVisible = true
        view.refreshPaneActiveState()
        #expect(!doc.isPaneActive)
        #expect(row.textContentStorage.attributedString?.string == "First second")
        reducer.apply(.thinkingDelta(" third"), reveal: true)
        #expect(row.textContentStorage.attributedString?.string == "First second third")
    }

    @Test @MainActor func answerBelowAShrinkingRowNeverMovesUp() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        var items = (0..<20).map { Self.prose("filler-\($0)", "Earlier paragraph \($0) with enough text to take some room.") }
        items.append(TranscriptItem(id: "call-t", payload: .tool(Self.liveShell(running: true), isExpanded: true), spacingAfter: 5))
        items.append(Self.prose("answer", "The build passed and the tests are green."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let toolIdx = try #require(doc.indexOfItem(id: "call-t"))
        let liveHeight = doc.layoutEngine.entries[toolIdx].height
        let answerY = try #require(Self.screenY("answer", doc, scrollView))

        // The row settles to a shorter result while the answer below it is on screen: it keeps its
        // height, and the answer stays exactly where it was.
        doc.upsertItem(TranscriptItem(id: "call-t", payload: .tool(Self.liveShell(running: false), isExpanded: true), spacingAfter: 5))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.shrinkHolds.isHolding("call-t"))
        #expect(doc.layoutEngine.entries[toolIdx].height == liveHeight)
        #expect(try #require(Self.screenY("answer", doc, scrollView)) >= answerY - 0.5)

        // Once new content pushes it off the top, it shrinks there, out of sight: what is on
        // screen doesn't move, and the view stays at the bottom.
        for n in 0..<20 {
            doc.upsertItem(Self.prose("after-\(n)", "Later paragraph \(n) that keeps the view following the bottom."))
        }
        doc.layoutSubtreeIfNeeded()
        let lastY = try #require(Self.screenY("after-19", doc, scrollView))
        doc.layoutSubtreeIfNeeded()
        #expect(!doc.shrinkHolds.isHolding("call-t"))
        let settledIdx = try #require(doc.indexOfItem(id: "call-t"))
        #expect(doc.layoutEngine.entries[settledIdx].height < liveHeight)
        #expect(abs(try #require(Self.screenY("after-19", doc, scrollView)) - lastY) < 0.5)
    }

    /// A live document that groups calls, as the app does.
    @MainActor private static func liveDoc() -> (TranscriptScrollView, TranscriptDocumentView) {
        let (scroll, doc) = stabilityDoc()
        doc.groupTools = true
        return (scroll, doc)
    }

    @MainActor private static func goLive(_ doc: TranscriptDocumentView) {
        doc.setTurnLive(true) { _ in NSView() }
        doc.layoutSubtreeIfNeeded()
    }

    private static func shellRow(_ id: String, running: Bool) -> TranscriptItem {
        TranscriptItem(id: id, payload: .tool(liveShell(running: running), isExpanded: false), spacingAfter: 5)
    }

    @Test @MainActor func theLiveHeadingStaysPutWhileCallsRunAndFoldUnderIt() throws {
        let (scroll, doc) = Self.liveDoc()
        doc.setItems((0..<30).map { Self.prose("row-\($0)", "Paragraph \($0) in the transcript.") }, pinToBottom: true)
        Self.goLive(doc)
        #expect(doc.liveHeadingID == LiveHeading.rowID)
        doc.upsertItem(Self.shellRow("call-a", running: true))
        doc.layoutSubtreeIfNeeded()
        let view = try #require(doc.liveHeadingView)
        func documentY() -> CGFloat { view.frame.minY }
        let start = documentY()
        // Its line spans what a tool row does, so its spinner and text line up with theirs.
        let column = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        #expect(view.frame.minX == column.originX - min(ToolRowHeader.hang, column.originX))

        doc.upsertItem(Self.shellRow("call-a", running: false))
        doc.upsertItem(Self.shellRow("call-b", running: true))
        doc.layoutSubtreeIfNeeded()
        // One settled call keeps its row under the heading's own.
        #expect(doc.liveHeadingID == LiveHeading.rowID)
        #expect(documentY() == start)
        doc.upsertItem(Self.shellRow("call-b", running: false))
        doc.upsertItem(Self.shellRow("call-c", running: true))
        doc.layoutSubtreeIfNeeded()
        // Two fold into a group, which becomes the heading in the same place.
        #expect(doc.liveHeadingID == "tool-group-call-a")
        #expect(doc.indexOfItem(id: LiveHeading.rowID) == nil)
        #expect(documentY() == start)
        #expect(doc.liveHeading.row?.hasRunningCall == true)
        #expect(doc.liveHeading.row?.summary == "2 shells")

        let answerY = try #require(Self.screenY("row-29", doc, scroll))
        doc.setTurnLive(false) { _ in NSView() }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == nil)
        #expect(doc.liveHeading.row == nil)
        #expect(abs(try #require(Self.screenY("row-29", doc, scroll)) - answerY) < 0.5)
    }

    @Test @MainActor func theLineJoinsWorkToTheLiveHeading() throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.setItems([Self.prose("intro", "Starting."), Self.shellRow("old", running: false)], pinToBottom: true)
        doc.upsertItem(Self.prose("text", "Now the work."))
        doc.layoutSubtreeIfNeeded()
        let column = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        let edge = column.originX - min(ToolRowHeader.hang, column.originX)
        func frame(_ id: String) throws -> CGRect { try #require(doc.mountedRow(forItemID: id)).frame }

        Self.goLive(doc)
        for id in ["call-a", "call-b", "call-c"] { doc.upsertItem(Self.shellRow(id, running: true)) }
        doc.layoutSubtreeIfNeeded()
        let stepped = edge + TranscriptItem.depthIndent
        for id in ["call-a", "call-b", "call-c"] { #expect(try frame(id).minX == stepped) }
        // Their clocks stay on the column's right edge, and earlier work stays where it was.
        #expect(try frame("call-a").maxX == column.originX + column.proseWidth)
        #expect(try frame("old").minX == edge)
        // One line, from the heading down to the last call.
        func line() throws -> NestingGuides.Guide {
            #expect(doc.shownNestingGuides.count == 1)
            return try #require(doc.shownNestingGuides.first)
        }
        #expect(try line().top == frame(LiveHeading.rowID).maxY)
        let lineID = try line().id
        #expect(try line().hookY > frame("call-c").minY)
        #expect(try line().hookY < frame("call-c").maxY)

        // Opening the heading and closing it again doesn't move what runs below sideways.
        doc.upsertItem(Self.shellRow("call-a", running: false))
        doc.upsertItem(Self.shellRow("call-b", running: false))
        doc.layoutSubtreeIfNeeded()
        // The heading is another row now, and the line still the same one.
        #expect(doc.liveHeadingID == "tool-group-call-a")
        #expect(try line().id == lineID)
        #expect(try frame("call-c").minX == stepped)
        doc.toggleExpansionForAccessibility(id: "tool-group-call-a")
        doc.layoutSubtreeIfNeeded()
        for id in ["call-a", "call-c"] { #expect(try frame(id).minX == stepped) }
        #expect(try line().hookY > frame("call-c").minY)
        doc.toggleExpansionForAccessibility(id: "tool-group-call-a")
        doc.layoutSubtreeIfNeeded()
        #expect(try frame("call-c").minX == stepped)

        doc.setTurnLive(false) { _ in NSView() }
        doc.layoutSubtreeIfNeeded()
        #expect(try frame("call-c").minX == edge)
        #expect(doc.shownNestingGuides.isEmpty)
    }

    /// A wide edit slides left of the column where the window is too narrow for it, but not
    /// off the line that joins it to the heading.
    @Test @MainActor func aWideEditStaysOnTheLineUnderTheLiveHeading() throws {
        let (scroll, doc) = Self.liveDoc()
        scroll.frame.size.width = 1000
        scroll.layoutSubtreeIfNeeded()
        let patch = "+" + String(repeating: "wide ", count: 60)
        let diff = DiffPayload(callID: "edit", path: "test.swift", operation: "edit", patch: patch,
                               added: 1, removed: 0, isPreview: false, truncated: false, depth: 0)
        doc.setItems([
            Self.prose("intro", "Starting."),
            TranscriptItem(id: "edit", payload: .diff(diff, isExpanded: true)),
        ], pinToBottom: true)
        let column = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        func x() throws -> CGFloat { try doc.rowSpan(at: #require(doc.indexOfItem(id: "edit"))).x }
        doc.toggleRowWidth(for: "edit")
        #expect(try x() < column.originX - ToolRowHeader.hang)
        Self.goLive(doc)
        #expect(doc.liveHeadingID == LiveHeading.rowID)
        #expect(try x() == column.originX - ToolRowHeader.hang + TranscriptItem.depthIndent)
    }

    @Test @MainActor func streamingTextStandsInForTheLiveHeading() throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.beginStreamingTurn(prompt: "Fix it")
        Self.goLive(doc)
        #expect(doc.items.last?.id == LiveHeading.rowID)
        let headingY = try #require(Self.screenY(LiveHeading.rowID, doc, scroll))

        // The first words land where the heading was.
        doc.beginStreamingMessage(id: "note")
        doc.appendStreamingDelta("Looking at the code first.\n\nThen the tests.\n\n")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == nil)
        let note = try #require(Narration.latestAnswerStart(in: doc.items))
        let noteID = doc.items[note.index].id
        #expect(abs(try #require(Self.screenY(noteID, doc, scroll)) - headingY) < 0.5)

        // The work after it brings the heading back, below the text, which stays where it is.
        doc.appendStreamingToolCall(Self.liveShell(running: true))
        doc.layoutSubtreeIfNeeded()
        let heading = try #require(doc.indexOfItem(id: LiveHeading.rowID))
        #expect(heading == doc.items.count - 2)
        #expect(abs(try #require(Self.screenY(noteID, doc, scroll)) - headingY) < 0.5)

        // More text after the work: the heading goes, and nothing that stays moves down.
        doc.beginStreamingMessage(id: "answer")
        doc.appendStreamingDelta("All done.\n\n")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: LiveHeading.rowID) == nil)
        #expect(abs(try #require(Self.screenY(noteID, doc, scroll)) - headingY) < 0.5)
    }

    /// The spinner has a line of its own, which a group gives back when its heading leaves.
    @Test @MainActor func aGroupLosesTheSpinnersLineBeforeTextLandsUnderIt() throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.beginStreamingTurn(prompt: "Fix it")
        Self.goLive(doc)
        doc.beginStreamingMessage(id: "note")
        doc.appendStreamingDelta("Looking at the code first.\n\n")
        let noteID = doc.items[try #require(Narration.latestAnswerStart(in: doc.items)).index].id
        for id in ["call-a", "call-b"] { doc.upsertItem(Self.shellRow(id, running: false)) }
        doc.layoutSubtreeIfNeeded()
        let group = "tool-group-call-a"
        #expect(doc.liveHeadingID == group)
        let row = try #require(doc.mountedRow(forItemID: group) as? ToolGroupCardView)
        #expect(row.frame.height == LiveHeading.height)
        #expect(row.hugRect.minY > LiveHeading.spinnerLineHeight)
        #expect(row.hugRect.maxY <= LiveHeading.height)
        let noteY = try #require(Self.screenY(noteID, doc, scroll))

        doc.beginStreamingMessage(id: "answer")
        doc.appendStreamingDelta("All done.\n\n")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == nil)
        #expect(!doc.shrinkHolds.isHolding(group))
        #expect(doc.mountedRow(forItemID: group)?.frame.height == ToolRowHeader.height)
        #expect(abs(try #require(Self.screenY(noteID, doc, scroll)) - noteY) < 0.5)
        let answerID = try #require(doc.items.last?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scroll))
        doc.appendStreamingDelta("Really.\n\n")
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY(answerID, doc, scroll)) - answerY) < 0.5)
    }

    /// A reconnect catches up in one batch that mounts once, with the text already in place.
    @Test @MainActor func aGroupLosesTheSpinnersLineInACatchUpToo() throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.beginStreamingTurn(prompt: "Fix it")
        Self.goLive(doc)
        for id in ["call-a", "call-b"] { doc.upsertItem(Self.shellRow(id, running: false)) }
        doc.layoutSubtreeIfNeeded()
        let group = "tool-group-call-a"
        #expect(doc.mountedRow(forItemID: group)?.frame.height == LiveHeading.height)
        doc.coalescingProjection(deferringMounts: true) {
            doc.beginStreamingMessage(id: "answer")
            doc.appendStreamingDelta("All done.\n\n")
        }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == nil)
        #expect(!doc.shrinkHolds.isHolding(group))
        #expect(doc.mountedRow(forItemID: group)?.frame.height == ToolRowHeader.height)
    }

    @Test @MainActor func aModelGoneQuietAfterTextGetsItsHeadingBack() async throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.beginStreamingTurn(prompt: "Fix it")
        Self.goLive(doc)
        doc.beginStreamingMessage(id: "note")
        doc.appendStreamingDelta("Writing a long file next.\n\n")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == nil)
        let text = try #require(doc.items.last?.id)
        let before = try #require(Self.screenY(text, doc, scroll))
        for _ in 0..<60 where doc.liveHeadingID == nil {
            doc.stepDisplayLinkForTesting(dt: 0.1)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(doc.items.last?.id == LiveHeading.rowID)
        // Resumed text goes on where it was, with no heading between its parts.
        doc.appendStreamingDelta("One more thought.\n\n")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: LiveHeading.rowID) == nil)
        #expect(abs(try #require(Self.screenY(text, doc, scroll)) - before) < 0.5)
    }

    /// The app hears that a turn ended before it hears the session is no longer busy.
    @Test @MainActor func aTurnEndingUnderTheLiveHeadingClosesOnItsAnswer() async throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        Self.goLive(doc)
        #expect(!doc.reportedHasItems)
        doc.beginStreamingTurn(prompt: "Fix it")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.liveHeadingID == LiveHeading.rowID)
        #expect(doc.accessibilityMetadata(for: try #require(doc.items.last)).label == "Working")
        for (id, ending) in [("one", "All fixed.\n\n"), ("two", "Fixed:\n\n```\nmake test\n```\n\n")] {
            doc.beginStreamingMessage(id: id)
            doc.appendStreamingDelta(ending)
            doc.finishStreamingMessage()
            for _ in 0..<60 where doc.liveHeadingID == nil {
                doc.stepDisplayLinkForTesting(dt: 0.1)
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(doc.items.last?.id == LiveHeading.rowID)
            doc.finishStreamingTurn(status: .complete)
            doc.layoutSubtreeIfNeeded()
            switch try #require(doc.items.last).payload {
            case .answerActions, .prose(_, _, _, true, _, _): break
            default: Issue.record("\(id) has no copy button")
            }
            doc.beginStreamingTurn(prompt: "Again")
        }
    }

    @Test @MainActor func notesAfterAFailureJoinItUnderTheLiveHeading() throws {
        let (scroll, doc) = Self.liveDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.beginStreamingTurn(prompt: "Fix it")
        Self.goLive(doc)
        func note(_ id: String) -> TranscriptItem {
            TranscriptItem(id: id, payload: .note(text: id, tone: .error), spacingAfter: 4)
        }
        doc.upsertNote(note("expired"), reveal: false)
        #expect(doc.items.last?.id == LiveHeading.rowID)
        doc.finishStreamingTurn(status: .failed, suppressStatusBadge: true)
        doc.upsertNote(note("signing-in"), reveal: false)
        doc.upsertNote(note("signed-in"), reveal: false)
        doc.setTurnLive(false) { _ in NSView() }
        let rows = doc.items.suffix(3)
        #expect(rows.map(\.id) == ["expired", "signing-in", "signed-in"])
        #expect(rows.map(\.spacingAfter) == [4, 4, LiveTurn.endSpacing])
    }

    @Test @MainActor func aRunningTurnHidesTheResultAndOffersLatest() throws {
        let (scroll, doc) = Self.stabilityDoc()
        doc.setItems((0..<30).map { Self.prose("row-\($0)", "Paragraph \($0) in the transcript.") }, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let result = NSView()
        doc.installResultFooter(result)
        Self.goLive(doc)
        #expect(result.isHidden)
        let liveHeight = doc.layoutEngine.totalHeight
        let answerY = try #require(Self.screenY("row-29", doc, scroll))
        // A late result measurement moves nothing.
        doc.setResultFooterHeight(140)
        #expect(doc.layoutEngine.totalHeight == liveHeight)
        #expect(abs(try #require(Self.screenY("row-29", doc, scroll)) - answerY) < 0.5)
        doc.setResultFooterHeight(0)

        // Even a short scroll that hides the end offers Latest, never two controls.
        scroll.jumpControlInRow = true
        doc.unpinFromBottom()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.contentView.bounds.minY - 70))
        scroll.reflectScrolledClipView(scroll.contentView)
        doc.refreshJumpToBottomVisibility()
        #expect(scroll.showsLatest)
        #expect(!scroll.isJumpToBottomVisible)
        scroll.isContentVisible = false
        #expect(!scroll.showsLatest)
        scroll.isContentVisible = true
        #expect(scroll.showsLatest)
        scroll.jumpToBottomPressed()
        #expect(!scroll.showsLatest)
        #expect(doc.following.followsBottom)

        let beforeFinish = try #require(Self.screenY("row-29", doc, scroll))
        doc.setTurnLive(false) { _ in NSView() }
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY("row-29", doc, scroll)) - beforeFinish) < 0.5)
        #expect(!result.isHidden)
    }

    @Test @MainActor func aFinishedAnswerIsNotMovedOrMarked() throws {
        let (scroll, doc) = Self.stabilityDoc()
        doc.following.holdsAtAnswers = true
        doc.foldsFinishedWork = true
        doc.installResultFooter(NSView())
        doc.beginStreamingTurn(prompt: "Explain this")
        doc.beginStreamingMessage(id: "answer")
        for i in 0..<45 { doc.appendStreamingDelta("Paragraph \(i) with enough text to read.\n\n") }
        doc.layoutSubtreeIfNeeded()
        let start = try #require(Narration.latestAnswerStart(in: doc.items))
        let id = doc.items[start.index].id
        let before = try #require(Self.screenY(id, doc, scroll))
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY(id, doc, scroll)) - before) < 1)
        #expect(doc.answerRule?.isHidden != false)
        doc.setResultFooterHeight(200)
        #expect(abs(try #require(Self.screenY(id, doc, scroll)) - before) < 1)
    }

    @Test @MainActor func aRuleMarksTheAnswerOnlyUnderOpenWork() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.foldsFinishedWork = false
        doc.beginStreamingTurn(prompt: "Build it")
        doc.upsertItem(TranscriptItem(
            id: "call-t", payload: .tool(Self.liveShell(running: false), isExpanded: false), spacingAfter: 5))
        doc.appendCompleteMessage(id: "answer", markdown: "Done.")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.answerRule?.isHidden != false)
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        let rule = try #require(doc.answerRule)
        #expect(!rule.isHidden)
        let start = try #require(Narration.latestAnswerStart(in: doc.items))
        let answer = doc.layoutEngine.entries[start.index], work = doc.layoutEngine.entries[start.index - 1]
        #expect(rule.frame.minY >= work.yOffset + work.height && rule.frame.maxY <= answer.yOffset)

        // An answer straight under its prompt needs no line.
        doc.beginStreamingTurn(prompt: "Thanks")
        doc.appendCompleteMessage(id: "bye", markdown: "Any time.")
        doc.finishStreamingTurn(status: .complete)
        doc.layoutSubtreeIfNeeded()
        #expect(rule.isHidden)
    }

    @Test @MainActor func resultFooterNeverMovesTextTheReaderIsOn() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        var items = (0..<30).map { Self.prose("filler-\($0)", "Earlier paragraph \($0) with enough text to take some room.") }
        items.append(Self.prose("answer", "The build passed and the tests are green."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let footer = NSView()
        doc.installResultFooter(footer)
        let answerIdx = try #require(doc.indexOfItem(id: "answer"))
        let answerOffset = doc.layoutEngine.entries[answerIdx].yOffset
        let bareHeight = doc.layoutEngine.totalHeight

        // Following the bottom: the result lands below the answer and the view follows it,
        // as it would follow one more row. No row moves in the document.
        doc.setResultFooterHeight(120)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.layoutEngine.totalHeight > bareHeight + 119)
        #expect(doc.layoutEngine.entries[answerIdx].yOffset == answerOffset)
        #expect(footer.frame.minY >= answerOffset + doc.layoutEngine.entries[answerIdx].height)
        #expect(footer.frame.maxY <= doc.layoutEngine.totalHeight)
        let viewportBottom = scrollView.contentView.bounds.maxY - scrollView.contentInsets.bottom
        #expect(footer.frame.maxY <= viewportBottom + 0.5)

        // A result taller than the room left stops following at its top: the reader starts
        // reading it there rather than at its end, and "Jump to bottom" goes the rest.
        let viewportHeight = scrollView.contentView.bounds.height
        doc.setResultFooterHeight(viewportHeight * 2)
        doc.layoutSubtreeIfNeeded()
        #expect(!doc.following.followsBottom)
        let footerTopOnScreen = footer.frame.minY - scrollView.contentView.bounds.origin.y
        #expect(abs(footerTopOnScreen - ScrollFollowing.answerTopMargin) < 1)
        // Growing further (a PR status landing) leaves the reader where they are.
        let heldOrigin = scrollView.contentView.bounds.origin.y
        doc.setResultFooterHeight(viewportHeight * 2 + 80)
        doc.layoutSubtreeIfNeeded()
        #expect(abs(scrollView.contentView.bounds.origin.y - heldOrigin) < 0.5)
        // Asking for the bottom goes to the result's end.
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        #expect(footer.frame.maxY <= scrollView.contentView.bounds.maxY + 0.5)
        #expect(footer.frame.maxY >= scrollView.contentView.bounds.maxY - 40)
        doc.setResultFooterHeight(120)
        doc.layoutSubtreeIfNeeded()

        // The next turn starts and the result goes away: the answer on screen stays put
        // rather than dropping into the space it left.
        let answerY = try #require(Self.screenY("answer", doc, scrollView))
        doc.setResultFooterHeight(0)
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY("answer", doc, scrollView)) - answerY) < 0.5)
        #expect(doc.layoutEngine.totalHeight == bareHeight)

        // Reading earlier in the session: the result changing size below moves nothing on screen.
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: 60))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.layoutSubtreeIfNeeded()
        #expect(!doc.following.followsBottom)
        let fillerY = try #require(Self.screenY("filler-3", doc, scrollView))
        doc.setResultFooterHeight(200)
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY("filler-3", doc, scrollView)) - fillerY) < 0.5)
        doc.setResultFooterHeight(40)
        doc.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY("filler-3", doc, scrollView)) - fillerY) < 0.5)

        doc.removeResultFooter()
        #expect(footer.superview == nil)
        #expect(doc.layoutEngine.totalHeight == bareHeight)
    }

    @Test @MainActor func readerCollapsingARowAboveAnAnswerIsNotHeld() {
        let (_, doc) = Self.stabilityDoc()
        let settled = PeekToolCall(
            id: 1, name: "shell", detail: "make test", failed: false, elapsedSeconds: 3,
            command: "make test", output: (1...12).map { "line \($0)" }.joined(separator: "\n"))
        doc.setItems([
            TranscriptItem(id: "call-t", payload: .tool(settled, isExpanded: false), spacingAfter: 5),
            Self.prose("answer", "Done."),
        ], pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let collapsedHeight = doc.layoutEngine.entries[0].height
        doc.toggleExpansionForAccessibility(id: "call-t")
        doc.layoutSubtreeIfNeeded()
        #expect(doc.layoutEngine.entries[0].height > collapsedHeight)
        doc.toggleExpansionForAccessibility(id: "call-t")
        doc.layoutSubtreeIfNeeded()
        #expect(!doc.shrinkHolds.isHolding("call-t"))
        #expect(abs(doc.layoutEngine.entries[0].height - collapsedHeight) < 0.5)
    }

    @Test @MainActor func foldedJobWaitNeverMovesTheAnswerUp() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Build", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "building app · make build", command: "make build", purpose: "building app"), reveal: false)
        reducer.apply(.toolSummary(
            callID: "bg1", parentCallID: "", name: "shell",
            detail: "building app · make build → j13 · still running", command: "make build",
            failed: false, elapsedSeconds: 0.02, error: "",
            result: "[j13 · running · pid 100 · 2ms] Started in the background.\nCommand: make build",
            isBackgroundJob: true), reveal: false)
        reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j13", command: "make build", purpose: "building app"), reveal: false)
        reducer.apply(.commandOutput(callID: "w1", command: "make build", output: "compiling a\ncompiling b"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        reducer.apply(.toolSummary(
            callID: "w1", parentCallID: "", name: "wait_for_job", detail: "j13 · exit 0", command: "make build",
            failed: false, elapsedSeconds: 4, error: "", result: "compiling b\n[j13 · exit 0 · 4s]",
            isBackgroundJob: false, exitCode: 0), reveal: false)
        reducer.apply(.message(markdown: "The build finished cleanly."), reveal: false)
        doc.layoutSubtreeIfNeeded()
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))

        // The job's own exit lands after the answer: it settles the row in place.
        reducer.apply(.toolSummary(
            callID: "", parentCallID: "", name: "shell", detail: "building app → j13 · exit 0", command: "make build",
            failed: false, elapsedSeconds: 4.2, error: "", result: "compiling a\ncompiling b\n[j13 · exit 0 · 4s]",
            isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(Self.screenY(answerID, doc, scrollView)) >= answerY - 0.5)
    }

    /// Grouping on, in a window, with real timers: a card the reader was using when the
    /// answer arrived must not fold away above it later.
    @Test @MainActor func cardInUseWhenTheAnswerArrivesDoesNotFoldAboveItLater() async throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.2
        let reducer = TranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Read two", isSide: false, runID: "r1"), reveal: false)
        for id in ["t1", "t2"] {
            reducer.apply(.toolStarted(callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "", purpose: ""), reveal: true)
            reducer.apply(.toolSummary(callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "one\ntwo\nthree", isBackgroundJob: false), reveal: true)
        }
        // The reader opens the second card, so it stays out when the answer folds the run.
        doc.toggleExpansionForAccessibility(id: "call-t2")
        doc.beginStreamingMessage(id: "m1")
        doc.appendStreamingDelta("Here is what I found.\n\n")
        #expect(doc.indexOfItem(id: "call-t2") != nil)

        // Closing it is the reader's own move; after that nothing may pull the answer up.
        doc.toggleExpansionForAccessibility(id: "call-t2")
        doc.layoutSubtreeIfNeeded()
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))
        try await Task.sleep(nanoseconds: 700_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "call-t2") != nil)
        #expect(try #require(Self.screenY(answerID, doc, scrollView)) >= answerY - 0.5)
    }

    @Test @MainActor func tableMeasuredHeightNeverShrinksBelowEstimate() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        func cell(_ text: String) -> MarkdownTableCell { MarkdownTableCell(markdown: text, plainText: text) }
        let headed = MarkdownTable(
            headers: ["Name", "Time"].map(cell),
            alignments: [.natural, .natural],
            rows: [
                ["parse", "12 ms"].map(cell),
                ["emit", "4 ms"].map(cell),
            ])
        let headerless = MarkdownTable(
            headers: [],
            alignments: [.left, .right],
            rows: [["only", "1"].map(cell)])

        let headedEstimate = TableBlockView.estimatedHeight(for: headed, typography: doc.typography)
        let headerlessEstimate = TableBlockView.estimatedHeight(for: headerless, typography: doc.typography)

        let view = TableBlockView(frame: .zero)
        let headedMeasured = view.configure(
            table: headed, width: 600, metrics: nil, typography: doc.typography,
            theme: theme, documentView: nil, selectedRange: nil)
        let headerlessMeasured = view.configure(
            table: headerless, width: 600, metrics: nil, typography: doc.typography,
            theme: theme, documentView: nil, selectedRange: nil)
        #expect(headedMeasured >= headedEstimate)
        #expect(headerlessMeasured >= headerlessEstimate)

        // Mounting a table above an answer row never holds a shrink or pulls the answer upward.
        doc.setItems([
            TranscriptItem(id: "tbl", payload: .table(headed), spacingAfter: 10),
            Self.prose("answer", "The table settled cleanly."),
        ], pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let answerY = try #require(Self.screenY("answer", doc, scrollView))
        #expect(!doc.shrinkHolds.isHolding("tbl"))
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(Self.screenY("answer", doc, scrollView)) >= answerY - 0.5)
    }

    /// A long transcript of wrapped paragraphs with a few settled tool rows between them.
    private static func longTranscript(_ count: Int = 160) -> [TranscriptItem] {
        (0..<count).map { n in
            if n % 7 == 3 {
                let call = PeekToolCall(
                    id: n, name: "shell", detail: "make step-\(n)", failed: false, elapsedSeconds: 2,
                    command: "make step-\(n)", output: (1...(n % 5 + 2)).map { "out \($0)" }.joined(separator: "\n"))
                return TranscriptItem(id: "tool-\(n)", payload: .tool(call, isExpanded: false), spacingAfter: 4)
            }
            let words = String(repeating: "word\(n) and **more** text with `code` ", count: n % 9 + 2)
            return prose("p-\(n)", "Paragraph \(n): \(words)")
        }
    }

    /// Opening or closing a panel resizes the transcript on every animation frame. Until the
    /// width stops changing only the visible rows re-lay out; the rest are measured afterwards,
    /// and none of it moves the rows the reader is looking at.
    @Test @MainActor func rewrapDefersOffscreenMeasuringAndKeepsVisibleTextStill() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.setItems(Self.longTranscript(), pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.totalHeight / 2))
        scrollView.reflectScrolledClipView(clip)
        let range = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let trackedID = doc.items[range.lowerBound].id
        let before = try #require(Self.screenY(trackedID, doc, scrollView))

        // Several frames of a panel animation.
        for width in stride(from: 700, through: 520, by: -45) {
            scrollView.frame.size.width = CGFloat(width)
            scrollView.layoutSubtreeIfNeeded()
            #expect(doc.isWidthSettling)
            #expect(abs(try #require(Self.screenY(trackedID, doc, scrollView)) - before) <= 0.5, "frame at \(width)")
        }
        // Rows outside the viewport wait for the width to settle.
        #expect(doc.layoutEngine.entries.contains { !$0.isMeasured })
        let visible = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        for i in visible { #expect(doc.layoutEngine.entries[i].isMeasured, "visible row \(i)") }

        doc.finishWidthSettling()
        #expect(!doc.isWidthSettling)
        #expect(abs(try #require(Self.screenY(trackedID, doc, scrollView)) - before) <= 0.5)
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.entries.contains { !$0.isMeasured })
        #expect(abs(try #require(Self.screenY(trackedID, doc, scrollView)) - before) <= 0.5)
    }

    /// The reader scrolling up right after a rewrap ends the settle window, so rows entering
    /// at the top are measured in the overscan band (scroll-compensated), not across the edge.
    @Test @MainActor func scrollingUpWhileARewrapSettlesNeverShovesVisibleText() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.setItems(Self.longTranscript(), pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.totalHeight / 2))
        scrollView.reflectScrolledClipView(clip)
        // Wider: rows above re-wrap shorter, the case that would pull text up.
        scrollView.frame.size.width = 1000
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.isWidthSettling)

        doc.handleWillStartLiveScroll()
        #expect(!doc.isWidthSettling)
        for step in 0..<12 {
            let range = doc.layoutEngine.visibleRange(in: doc.visibleRect)
            let trackedID = doc.items[range.upperBound - 1].id
            let before = try #require(Self.screenY(trackedID, doc, scrollView))
            clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - 60))
            scrollView.reflectScrolledClipView(clip)
            let after = try #require(Self.screenY(trackedID, doc, scrollView))
            #expect(abs(after - (before + 60)) <= 0.5, "content shifted at step \(step)")
        }
        doc.handleDidEndLiveScroll()
    }

    /// Pinned to the bottom, a rewrap and the deferred measuring of everything above keep the
    /// last answer at the bottom of the viewport.
    @Test @MainActor func pinnedRewrapStaysAtTheBottomThroughDeferredMeasuring() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        var items = Self.longTranscript()
        items.append(Self.prose("answer", "The final answer sits at the bottom."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        func distanceFromBottom() -> CGFloat {
            StickyBottomState.bottomOriginY(
                documentHeight: doc.frame.height,
                clipHeight: clip.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom) - clip.bounds.origin.y
        }
        #expect(abs(distanceFromBottom()) <= 0.5)
        let answerY = try #require(Self.screenY("answer", doc, scrollView))

        scrollView.frame.size.width = 560
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.isWidthSettling)
        #expect(abs(distanceFromBottom()) <= 0.5)
        doc.finishWidthSettling()
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.entries.contains { !$0.isMeasured })
        #expect(abs(distanceFromBottom()) <= 0.5)
        // Narrower text wraps taller, so the answer may only move down, never up.
        #expect(try #require(Self.screenY("answer", doc, scrollView)) >= answerY - 0.5)
    }

    /// A width change re-lays out cached text instead of parsing the Markdown again, including
    /// rows only ever measured off screen.
    @Test @MainActor func rewrapReusesParsedTextForEveryRow() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.setItems(Self.longTranscript(), pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        let first = try #require(doc.attributedCache.value(for: "p-0"))  // never mounted
        let last = try #require(doc.attributedCache.value(for: "p-159"))  // mounted
        #expect(doc.attributedCache.value(for: "tool-3") != nil)

        scrollView.frame.size.width = 540
        scrollView.layoutSubtreeIfNeeded()
        doc.finishWidthSettling()
        doc.measureOffscreenRows(budget: 10)
        #expect(doc.attributedCache.value(for: "p-0") === first)
        #expect(doc.attributedCache.value(for: "p-159") === last)
        #expect(doc.attributedCache.cost <= AttributedStringCache.costLimit)

        // A changed row is parsed again.
        doc.upsertItem(Self.prose("p-159", "Rewritten."))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.attributedCache.value(for: "p-159")?.string.contains("Rewritten") == true)
    }

    /// AppKit's responsive scrolling sends `prepareContent` and `boundsDidChange` for the same
    /// scroll tick; only the first walks the mounted rows.
    @Test @MainActor func oneScrollTickMountsOnce() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.setItems(Self.longTranscript(), pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.totalHeight / 2))
        scrollView.reflectScrolledClipView(clip)

        let start = doc.coveredMountRequestCounts
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - 40))  // boundsDidChange mounts
        scrollView.reflectScrolledClipView(clip)
        doc.prepareContent(in: doc.visibleRect)  // same tick: covered
        #expect(doc.coveredMountRequestCounts.mounted == start.mounted + 1)
        #expect(doc.coveredMountRequestCounts.skipped == start.skipped + 1)

        // A request reaching rows the last mount didn't cover mounts them.
        let visible = doc.visibleRect
        let beforeWider = doc.coveredMountRequestCounts
        doc.prepareContent(in: visible.insetBy(dx: 0, dy: -visible.height * 3))
        #expect(doc.coveredMountRequestCounts.mounted == beforeWider.mounted + 1)

        // Editing a row remounts it (and leaves the next request nothing to do).
        let range = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let editedID = doc.items[range.lowerBound].id
        doc.upsertItem(Self.prose(editedID, "Edited in place."))
        doc.handleBoundsDidChange()
        #expect(doc.attributedCache.value(for: editedID)?.string.contains("Edited in place.") == true)

        // A tick that moves the viewport mounts again.
        let beforeMove = doc.coveredMountRequestCounts
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - 40))
        scrollView.reflectScrolledClipView(clip)
        #expect(doc.coveredMountRequestCounts.mounted == beforeMove.mounted + 1)
    }

    /// A row too big for the cache budget still keeps its parsed text in the oversized slot, so
    /// a giant answer isn't parsed again on every remount and rewrap; the next giant replaces it.
    @Test @MainActor func oversizedRowKeepsItsParsedTextAcrossRewraps() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let words = "lorem ipsum dolor sit amet "
        let giantCount = AttributedStringCache.costLimit / 4 / words.count + 200
        let giant = String(repeating: words, count: giantCount)
        doc.setItems([
            Self.prose("before", "A short paragraph."),
            Self.prose("giant", giant),
        ], pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let parsed = try #require(doc.attributedCache.value(for: "giant"))
        #expect(parsed.length > AttributedStringCache.costLimit / 4)
        // Outside the budget: the normal cache isn't emptied for it.
        #expect(doc.attributedCache.cost < AttributedStringCache.costLimit / 4)
        #expect(doc.attributedCache.value(for: "before") != nil)

        scrollView.frame.size.width = 560
        scrollView.layoutSubtreeIfNeeded()
        doc.finishWidthSettling()
        #expect(doc.attributedCache.value(for: "giant") === parsed)

        doc.upsertItem(Self.prose("giant2", giant + "more"))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.attributedCache.value(for: "giant2") != nil)
        #expect(doc.attributedCache.value(for: "giant") == nil)
    }

    /// A programmatic jump while a rewrap settles (a tree click as the inspector animates open)
    /// ends the settle window, so the rows around where it lands mount with their overscan band
    /// and later measuring never moves the text on screen.
    @Test @MainActor func jumpingToATurnWhileARewrapSettlesKeepsVisibleTextStill() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let items = Self.longTranscript().map { item in
            item.id == "p-40"
                ? TranscriptItem(id: item.id, payload: item.payload, spacingAfter: item.spacingAfter, turnID: "t40")
                : item
        }
        doc.setItems(items, pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.totalHeight * 0.8))
        scrollView.reflectScrolledClipView(clip)
        // Wider: rows re-wrap shorter, the case that would pull text up.
        scrollView.frame.size.width = 1000
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.isWidthSettling)

        #expect(doc.scrollToTurn("t40"))
        #expect(!doc.isWidthSettling)
        // The band above the viewport is mounted and measured at the new width.
        let above = CGRect(x: 0, y: max(0, doc.visibleRect.minY - 300), width: 1000, height: 300)
        for i in doc.layoutEngine.visibleRange(in: above) where above.height > 0 {
            #expect(doc.layoutEngine.entries[i].isMeasured, "row \(i) above the viewport unmeasured")
        }

        let range = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let trackedID = doc.items[range.upperBound - 1].id
        let before = try #require(Self.screenY(trackedID, doc, scrollView))
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.entries.contains { !$0.isMeasured })
        #expect(abs(try #require(Self.screenY(trackedID, doc, scrollView)) - before) <= 0.5)
        for step in 0..<8 {
            let tracked = try #require(Self.screenY(trackedID, doc, scrollView))
            clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - 60))
            scrollView.reflectScrolledClipView(clip)
            let after = try #require(Self.screenY(trackedID, doc, scrollView))
            #expect(abs(after - (tracked + 60)) <= 0.5, "content shifted at step \(step)")
        }
    }

    /// Bounded background measuring only measures a neighborhood around the viewport after a
    /// width change, leaves far-away rows unmeasured (keeping `mayHaveUnmeasured` true so later
    /// scrolling measures them), and never shifts visible answer text.
    @Test @MainActor func boundedOffscreenMeasuringMeasuresViewportNeighborhoodWithoutMovingVisibleText() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.setItems(Self.longTranscript(220), pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.mayHaveUnmeasured)

        let visibleBefore = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let trackedID = doc.items[visibleBefore.upperBound - 1].id

        // Narrower width: rows wrap taller; finish width settling and measure only a ±20-row window.
        scrollView.frame.size.width = 560
        scrollView.layoutSubtreeIfNeeded()
        doc.finishWidthSettling()
        let beforeY = try #require(Self.screenY(trackedID, doc, scrollView))

        let measured = doc.measureOffscreenRows(budget: 10, maxDistance: 20)
        #expect(measured > 0)
        let afterY = try #require(Self.screenY(trackedID, doc, scrollView))
        #expect(abs(afterY - beforeY) <= 0.5, "visible answer text must stay still while pinned")

        let visibleNow = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let nearStart = max(0, visibleNow.lowerBound - 20)
        for i in nearStart..<visibleNow.lowerBound {
            #expect(doc.layoutEngine.entries[i].isMeasured, "row \(i) inside ±20 window should be measured")
        }
        #expect(!doc.layoutEngine.entries[0].isMeasured, "row 0 far outside ±20 window stays unmeasured")
        #expect(doc.layoutEngine.mayHaveUnmeasured, "far unmeasured rows keep mayHaveUnmeasured true")

        // Scrolled up near the top: measuring rows strictly below the mounted range updates
        // total height without shifting the visible row on screen.
        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: 400))
        scrollView.reflectScrolledClipView(clip)
        let topVisible = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let topTrackedID = doc.items[topVisible.lowerBound + 1].id
        let topBeforeY = try #require(Self.screenY(topTrackedID, doc, scrollView))
        let measuredTop = doc.measureOffscreenRows(budget: 10, maxDistance: 20)
        #expect(measuredTop > 0)
        #expect(doc.layoutEngine.entries[0].isMeasured, "scrolling near row 0 brings it into the ±20 window")
        let topAfterY = try #require(Self.screenY(topTrackedID, doc, scrollView))
        #expect(abs(topAfterY - topBeforeY) <= 0.5, "visible text near top must not shift")
    }

    /// Multiple offscreen rows above the viewport differing from their estimate by 0.5pt (one 2x
    /// Retina pixel) still accumulate into a real scroll shift; mounted views must be repositioned
    /// so visible answer text never jumps upward.
    @Test @MainActor func halfPointOffscreenMeasureDeltasAboveViewportKeepVisibleTextStill() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.setItems(Self.longTranscript(80), pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.mayHaveUnmeasured)

        doc.unpinFromBottom()
        let clip = scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: max(0, doc.layoutEngine.totalHeight - clip.bounds.height - 80)))
        scrollView.reflectScrolledClipView(clip)

        // Perturb 6 unmounted rows above the viewport by -0.5pt each, align mounted views to that
        // baseline, then mark them unmeasured so `measureOffscreenRows` sees six +0.5pt deltas.
        let perturbedIndices = 0..<6
        doc.perturbEstimatedHeightsForTesting(indices: perturbedIndices, delta: -0.5, backingScale: 2)

        let visible = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let trackedID = doc.items[visible.lowerBound + 1].id
        let beforeY = try #require(Self.screenY(trackedID, doc, scrollView))

        let measured = doc.measureOffscreenRows(budget: 10)
        #expect(measured >= perturbedIndices.count)
        let afterY = try #require(Self.screenY(trackedID, doc, scrollView))
        #expect(abs(afterY - beforeY) <= 0.5, "0.5pt offscreen deltas shifted visible text from \(beforeY) to \(afterY)")
    }

    /// An expired sign-in, signed in again and retried: once the retry completes, its error
    /// note turns calm. Only the colour changes, so the answer below it stays put.
    @Test @MainActor func resolvedSignInErrorNeverMovesTheAnswer() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r1"), reveal: false)
        Self.failLive(reducer, "Example credentials expired. Sign in again with `/login example`.")
        reducer.apply(.note("Signing in to Example in the browser (Ctrl+C cancels)."), reveal: false)
        reducer.apply(.note("Signed in to Example."), reveal: false)
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r2", continuation: .retry), reveal: false)
        reducer.apply(.message(markdown: "Fixed it."), reveal: false)
        doc.layoutSubtreeIfNeeded()
        let errorID = try #require(doc.items.first(where: { $0.kind == .note })?.id)
        let errorIdx = try #require(doc.indexOfItem(id: errorID))
        let errorHeight = doc.layoutEngine.entries[errorIdx].height
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))

        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        doc.layoutSubtreeIfNeeded()
        guard case .note(_, let tone) = try #require(doc.item(withID: errorID)).payload else {
            Issue.record("error row is no longer a note")
            return
        }
        #expect(tone == .resolvedError)
        #expect(abs(doc.layoutEngine.entries[errorIdx].height - errorHeight) < 0.5)
        #expect(abs(try #require(Self.screenY(answerID, doc, scrollView)) - answerY) < 0.5)
    }

    /// An error that says "visit <url>" shows the whole URL, wrapped; once a retry resolves
    /// it, the calm note keeps that same text (not the short `host/path…` label), so its
    /// height and the answer below it stay put.
    @Test @MainActor func resolvedErrorWithALongURLKeepsItsHeight() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let reducer = TranscriptEventReducer(documentView: doc)
        let url = "https://console.example.com/apis/api/platform.example.com/overview?project=sandbox-project-name"
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r1"), reveal: false)
        Self.failLive(reducer, "HTTP 403: The API is disabled. Enable it by visiting \(url) then retry.")
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r2", continuation: .retry), reveal: false)
        reducer.apply(.message(markdown: "Fixed it."), reveal: false)
        doc.layoutSubtreeIfNeeded()
        let errorID = try #require(doc.items.first(where: { $0.kind == .note })?.id)
        let errorIdx = try #require(doc.indexOfItem(id: errorID))
        let errorHeight = doc.layoutEngine.entries[errorIdx].height
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))

        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        doc.layoutSubtreeIfNeeded()
        guard case .note(let text, let tone) = try #require(doc.item(withID: errorID)).payload else {
            Issue.record("error row is no longer a note")
            return
        }
        #expect(tone == .resolvedError)
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let drawn = NoteRowView.attributedText(
            for: text, tone: tone, typography: Typography.shared.snapshot, theme: theme)
        #expect(drawn.string.contains(url))
        #expect(abs(doc.layoutEngine.entries[errorIdx].height - errorHeight) < 0.5)
        #expect(abs(try #require(Self.screenY(answerID, doc, scrollView)) - answerY) < 0.5)
    }

    @Test @MainActor func multiStepWorkFoldsBeforeStreamingAnswerWithoutMovingAnswerUp() async throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.25
        let reducer = TranscriptEventReducer(documentView: doc)

        for n in 0..<10 {
            reducer.apply(.turnStarted(prompt: "Earlier \(n)", isSide: false, runID: "old-\(n)"), reveal: false)
            reducer.apply(.message(markdown: "Earlier answer \(n) taking enough room to scroll."), reveal: false)
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "1\n2", isBackgroundJob: false), reveal: true)
        reducer.apply(.message(markdown: "Checked first file, checking second."), reveal: true)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "3\n4", isBackgroundJob: false), reveal: true)

        doc.beginStreamingMessage(id: "ans-1")
        doc.appendStreamingDelta("Here is the final answer.\n\n", reveal: false)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        let workIdx = try #require(doc.items.lastIndex { $0.kind == .toolGroup })
        #expect(doc.items[workIdx].id.hasPrefix(ToolGrouper.workGroupIDPrefix))
        if case .toolGroup(let payload) = doc.items[workIdx].payload {
            #expect(payload.totalCount == 2)
            #expect(payload.noteCount == 1)
        } else {
            Issue.record("Expected collapsed work group before streaming answer")
        }
        let workHeightBefore = doc.layoutEngine.entries[workIdx].height
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerIdx = try #require(doc.indexOfItem(id: answerID))
        let answerYOffsetBefore = doc.layoutEngine.entries[answerIdx].yOffset
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))

        try await Task.sleep(nanoseconds: 500_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(abs(doc.layoutEngine.entries[workIdx].height - workHeightBefore) < 0.5)
        #expect(doc.layoutEngine.entries[answerIdx].yOffset >= answerYOffsetBefore - 0.5)
        #expect(try #require(Self.screenY(answerID, doc, scrollView)) >= answerY - 0.5)
    }

    @Test @MainActor func cardInUseWhenAnswerArrivesDoesNotFoldIntoWorkGroupAboveVisibleAnswer() async throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.2
        let reducer = TranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Read two", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Reading first."), reveal: true)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "t1.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "t1.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "one\ntwo\nthree", isBackgroundJob: false), reveal: true)
        doc.toggleExpansionForAccessibility(id: "call-t1")

        doc.beginStreamingMessage(id: "m1")
        doc.appendStreamingDelta("Here is what I found.\n\n")
        #expect(doc.indexOfItem(id: "call-t1") != nil)

        doc.toggleExpansionForAccessibility(id: "call-t1")
        doc.layoutSubtreeIfNeeded()
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))
        try await Task.sleep(nanoseconds: 700_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "call-t1") != nil)
        #expect(try #require(Self.screenY(answerID, doc, scrollView)) >= answerY - 0.5)
    }

    @Test @MainActor func autoExpandedEditsGetTheirOwnRowsBelowTheFoldedRest() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.autoExpand = [.edits]
        let reducer = TranscriptEventReducer(documentView: doc)
        func shell(_ id: String) {
            reducer.apply(.toolSummary(callID: id, parentCallID: "", name: "shell", detail: "rg \(id)",
                                       command: "rg \(id)", failed: false, elapsedSeconds: 0.1, error: "",
                                       result: "ok", isBackgroundJob: false), reveal: false)
        }
        func edit(_ id: String) {
            reducer.apply(.editCompleted(callID: id, parentCallID: "", path: "\(id).swift", operation: "edit",
                                         patch: "+line", added: 1, removed: 0, truncated: false), reveal: false)
        }
        shell("s1"); shell("s2"); edit("e1"); shell("s3"); edit("e2")

        let group = try #require(doc.items.first)
        #expect(doc.items.map(\.id) == [group.id, "call-e1", "call-e2"])
        #expect(!doc.isItemExpanded(id: group.id))
        guard case .toolGroup(let pill) = group.payload else { Issue.record("expected a tool group"); return }
        #expect(pill.entries.map(\.id) == ["call-s1", "call-s2", "call-s3"])

        // Opening the pill shows the whole run in order; closing it folds the edits back in.
        doc.toggleExpansionForAccessibility(id: group.id)
        #expect(doc.items.map(\.id) == [group.id, "call-s1", "call-s2", "call-e1", "call-s3", "call-e2"])
        doc.toggleExpansionForAccessibility(id: group.id)
        #expect(doc.items.map(\.id) == [group.id])
    }

    @Test @MainActor func settlingAfterALiftedEditNeverMovesTheAnswerUpward() async throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.autoExpand = [.edits]
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.2
        let reducer = TranscriptEventReducer(documentView: doc)

        for n in 0..<8 {
            reducer.apply(.turnStarted(prompt: "Old \(n)", isSide: false, runID: "old-\(n)"), reveal: false)
            reducer.apply(.message(markdown: "Old answer \(n)."), reveal: false)
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }
        reducer.apply(.turnStarted(prompt: "Fix", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "s1", parentCallID: "", name: "shell", detail: "rg s1",
                                   command: "rg s1", failed: false, elapsedSeconds: 0.1, error: "",
                                   result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "a.swift", operation: "edit",
                                     patch: "+1", added: 1, removed: 0, truncated: false), reveal: false)
        reducer.apply(.toolStarted(callID: "s3", parentCallID: "", name: "shell", detail: "make test",
                                   command: "make test", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "s3", parentCallID: "", name: "shell", detail: "make test",
                                   command: "make test", failed: false, elapsedSeconds: 0.1, error: "",
                                   result: "ok", isBackgroundJob: false), reveal: true)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        // `s3` is held open below the edit: with one shell left to fold there is no pill yet.
        let ids = doc.items.map(\.id)
        #expect(Array(ids.suffix(3)) == ["call-s1", "call-e1", "call-s3"])

        // The answer folds `s3` in before it lands: `s1` turns into the pill above the edit.
        doc.beginStreamingMessage(id: "ans-1")
        doc.appendStreamingDelta("Fixed it.\n\n", reveal: false)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let tail = doc.items.suffix(3)
        guard case .toolGroup(let pill) = tail.first?.payload else { Issue.record("expected a pill"); return }
        #expect(pill.entries.map(\.id) == ["call-s1", "call-s3"])
        #expect(tail.dropFirst().map(\.id) == ["call-e1", answerID])

        let answerY = try #require(Self.screenY(answerID, doc, scroll))
        try await Task.sleep(nanoseconds: 600_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(Self.screenY(answerID, doc, scroll)) >= answerY - 0.5)
        #expect(doc.items.suffix(3).map(\.id) == tail.map(\.id))
    }

    @Test @MainActor func dimmedNotesWorkGroupShowsLiftedEditsInTheirPlace() throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = [.edits]
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Fix", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Checking first."), reveal: false)
        for (kind, id) in [("shell", "s1"), ("shell", "s2"), ("edit", "e1"), ("shell", "s3")] {
            if kind == "edit" {
                reducer.apply(.editCompleted(callID: id, parentCallID: "", path: "\(id).swift", operation: "edit",
                                             patch: "+1", added: 1, removed: 0, truncated: false), reveal: false)
            } else {
                reducer.apply(.toolSummary(callID: id, parentCallID: "", name: "shell", detail: "rg \(id)",
                                           command: "rg \(id)", failed: false, elapsedSeconds: 0.1, error: "",
                                           result: "ok", isBackgroundJob: false), reveal: false)
            }
        }
        reducer.apply(.message(markdown: "Done."), reveal: false)
        // The open work group lists the run in order, each call once.
        let calls = doc.items.map(\.id).filter { $0.hasPrefix("call-") }
        #expect(calls == ["call-s1", "call-s2", "call-e1", "call-s3"])
    }

    @Test @MainActor func autoExpandedEditRowsKeepDiffsFoldedAndRespectManualCollapse() throws {
        let (scroll, doc) = Self.stabilityDoc()
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = [.edits]
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Update", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Updating two files."), reveal: false)
        for id in ["a", "b"] {
            reducer.apply(.editCompleted(callID: id, parentCallID: "", path: "\(id).swift", operation: "edit",
                                         patch: "+line", added: 1, removed: 0, truncated: false), reveal: false)
        }
        reducer.apply(.message(markdown: "Updated."), reveal: false)
        doc.layoutSubtreeIfNeeded()
        let answer = try #require(doc.items.last?.id)
        let y = try #require(Self.screenY(answer, doc, scroll))
        let inner = try #require(doc.items.last(where: { $0.kind == .toolGroup })?.id)
        #expect(doc.items.filter { $0.kind == .diff }.count == 2)
        #expect(!doc.isItemExpanded(id: "call-a"))
        doc.autoExpand = [.edits, .search]
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(Self.screenY(answer, doc, scroll)) >= y - 0.5)
        doc.toggleExpansionForAccessibility(id: inner)
        doc.autoExpand = [.edits]
        #expect(!doc.isItemExpanded(id: inner))
        #expect(!doc.items.contains { $0.kind == .diff })
    }

    @Test @MainActor func liveSettleIntoFlattenedSingleRunWorkGroupNeverMovesAnswerUpward() async throws {
        let (scroll, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scroll) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.autoExpand = [.edits]
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.2
        let reducer = TranscriptEventReducer(documentView: doc)

        for n in 0..<8 {
            reducer.apply(.turnStarted(prompt: "Old \(n)", isSide: false, runID: "old-\(n)"), reveal: false)
            reducer.apply(.message(markdown: "Old answer \(n)."), reveal: false)
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }

        reducer.apply(.turnStarted(prompt: "Update", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Update the lifecycle tests:"), reveal: false)
        reducer.apply(.toolSummary(callID: "sh1", parentCallID: "", name: "shell", detail: "rg test", command: "rg test", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "Tests.swift", operation: "edit", patch: "+1", added: 1, removed: 0, truncated: false), reveal: false)
        reducer.apply(.toolStarted(callID: "e2", parentCallID: "", name: "edit_file", detail: "host.py", command: "", purpose: ""), reveal: true)
        reducer.apply(.editCompleted(callID: "e2", parentCallID: "", path: "host.py", operation: "edit", patch: "+1", added: 1, removed: 0, truncated: false), reveal: true)

        // Start streaming the answer right after `e2` settles, then let any hold timer run out.
        // Auto-expand lifts edits onto their own rows, so `e2` settles in place with no hold.
        doc.beginStreamingMessage(id: "ans-1")
        doc.appendStreamingDelta("Updated both tests.\n\n", reveal: false)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.filter { $0.kind == .toolGroup }.count == 1)
        #expect(doc.items.first { $0.id == "call-e2" }?.depth == 1)
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerIdxBefore = try #require(doc.indexOfItem(id: answerID))
        let beforeYOffset = doc.layoutEngine.entries[answerIdxBefore].yOffset
        let beforeY = try #require(Self.screenY(answerID, doc, scroll))

        try await Task.sleep(nanoseconds: 350_000_000)
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.filter { $0.kind == .toolGroup }.count == 1)
        #expect(doc.items.first { $0.id == "call-e2" }?.depth == 1)
        let answerIdxAfter = try #require(doc.indexOfItem(id: answerID))
        #expect(doc.layoutEngine.entries[answerIdxAfter].yOffset >= beforeYOffset - 0.5)
        #expect(try #require(Self.screenY(answerID, doc, scroll)) >= beforeY - 0.5)

        doc.finishStreamingMessage(reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)
        doc.layoutSubtreeIfNeeded()
        let answerIdxFinal = try #require(doc.indexOfItem(id: answerID))
        #expect(doc.layoutEngine.entries[answerIdxFinal].yOffset >= beforeYOffset - 0.5)

        // Growing a second tool run inside a manually expanded single-run work group above
        // visible prose auto-opens the newly materialized inner tool group instead of collapsing
        // rows and pulling the prose upward.
        doc.autoExpand = []
        doc.setItems([
            Self.prose("p0", "Before."),
            TranscriptItem(id: "n1", payload: .prose(markdown: "Step 1.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 6),
            TranscriptItem(id: "call-r1", payload: .tool(PeekToolCall(id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: ""), isExpanded: false), spacingAfter: 4),
            TranscriptItem(id: "call-r2", payload: .tool(PeekToolCall(id: 2, name: "read_file", detail: "b.swift", failed: false, elapsedSeconds: 0.1, command: ""), isExpanded: false), spacingAfter: 4),
            Self.prose("below", "Visible answer below."),
        ], pinToBottom: true)
        let workID = try #require(doc.items.first { $0.id.hasPrefix(ToolGrouper.workGroupIDPrefix) }?.id)
        doc.toggleExpansionForAccessibility(id: workID)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.first { $0.id == "call-r1" }?.depth == 1)
        let belowYBefore = try #require(Self.screenY("below", doc, scroll))

        // Insert a second note+tool before "below", making this a multi-run work group.
        let insertAt = try #require(doc.rawItems.firstIndex { $0.id == "below" })
        _ = doc.upsertItem(
            TranscriptItem(id: "n2", payload: .prose(markdown: "Step 2.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 6),
            insertAt: insertAt, reveal: false)
        _ = doc.upsertItem(
            TranscriptItem(id: "call-r3", payload: .tool(PeekToolCall(id: 3, name: "read_file", detail: "c.swift", failed: false, elapsedSeconds: 0.1, command: ""), isExpanded: false), spacingAfter: 4),
            insertAt: insertAt + 1, reveal: false)
        doc.layoutSubtreeIfNeeded()

        // The new inner group flattens into the expanded work group, keeping `call-r1` in place.
        #expect(doc.indexOfItem(id: "tool-group-call-r1") == nil)
        #expect(doc.items.first { $0.id == "call-r1" }?.depth == 1)
        #expect(try #require(Self.screenY("below", doc, scroll)) >= belowYBefore - 0.5)
    }

    @Test @MainActor func backgroundJobAfterCollapsedWorkGroupSettlesInPlaceWithoutMovingAnswer() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        let reducer = TranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Build", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Checking files first."), reveal: false)
        reducer.apply(.toolSummary(callID: "r1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "bg1", parentCallID: "", name: "shell", detail: "make build", command: "make build", purpose: "build"), reveal: false)
        reducer.apply(.toolSummary(callID: "bg1", parentCallID: "", name: "shell", detail: "make build → j13 · still running", command: "make build", failed: false, elapsedSeconds: 0.01, error: "", result: "[j13 · running · pid 10 · 1ms]", isBackgroundJob: true), reveal: false)
        reducer.apply(.message(markdown: "Build started."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .prose])
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))

        reducer.apply(.toolSummary(callID: "", parentCallID: "", name: "shell", detail: "build → j13 · exit 0", command: "make build", failed: false, elapsedSeconds: 5.0, error: "", result: "ok\n[j13 · exit 0 · 5s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .prose])
        #expect(abs(try #require(Self.screenY(answerID, doc, scrollView)) - answerY) < 0.5)
    }

    @Test @MainActor func offscreenHeldOpenToolNeverFoldsWithVisibleNarrationAboveAnswer() async throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 340)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.15
        let reducer = TranscriptEventReducer(documentView: doc)

        for n in 0..<8 {
            reducer.apply(.turnStarted(prompt: "Old \(n)", isSide: false, runID: "old-\(n)"), reveal: false)
            reducer.apply(.message(markdown: "Old answer \(n)."), reveal: false)
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "t1.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "t1.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "one\ntwo\nthree\nfour\nfive", isBackgroundJob: false), reveal: true)
        // Reader expands `call-t1` so `commitSettledBlocks` cannot fold it when the answer starts.
        doc.toggleExpansionForAccessibility(id: "call-t1")

        reducer.apply(.message(markdown: "Looking at the sub-agent next."), reveal: false)
        reducer.apply(.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", purpose: "check"), reveal: false)
        doc.beginStreamingMessage(id: "ans-1")
        doc.appendStreamingDelta("Here is the answer.\n\n", reveal: false)
        doc.layoutSubtreeIfNeeded()

        // Scroll so `call-t1` sits off-screen above the viewport while `narration` and the answer sit in view.
        let narrationIdx = try #require(doc.items.firstIndex { $0.kind == .narration })
        let narrationY = doc.layoutEngine.entries[narrationIdx].yOffset
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: narrationY - 6))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)

        // Reader collapses `call-t1` off-screen; releasing the hold later must not fold the visible
        // `.narration` row below it into a 1-line work group and pull the visible answer upward.
        doc.toggleExpansionForAccessibility(id: "call-t1")
        doc.layoutSubtreeIfNeeded()
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerY = try #require(Self.screenY(answerID, doc, scrollView))

        try await Task.sleep(nanoseconds: 450_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "call-t1") != nil)
        #expect(try #require(Self.screenY(answerID, doc, scrollView)) >= answerY - 0.5)
    }

    private static func delegateWorkerIdentity(
        model: String,
        lead: String = "antigravity:gemini-4-neon",
        reason: String = "auto"
    ) -> WorkerIdentity {
        WorkerIdentity(model: model, lead: lead, reason: reason)
    }

    @Test @MainActor func delegateModelBadgesNeverJumpHeightOrShiftAnswerBelow() throws {
        let (view, doc) = Self.stabilityDoc()
        doc.foldsFinishedWork = false
        doc.groupTools = true
        view.frame.size.width = 360

        let claude = Self.delegateWorkerIdentity(model: "claude:claude-opus-4-6")
        let gemini = Self.delegateWorkerIdentity(model: "antigravity:gemini-4-neon", lead: "claude:claude-opus-4-6")
        let codex = Self.delegateWorkerIdentity(model: "openai-codex:gpt-5.4")

        func agent(
            _ id: Int,
            running: Bool,
            failed: Bool = false,
            ticker: String? = nil,
            identity: WorkerIdentity?
        ) -> TranscriptItem {
            let nested = ticker.map {
                DelegateNestedSummary(totalCount: 2, failedCount: failed ? 1 : 0, runningCount: running ? 1 : 0, activeTicker: $0)
            }
            let call = PeekToolCall(
                id: id,
                name: "delegate_task",
                detail: "worker · Reviewing module \(id)",
                failed: failed,
                elapsedSeconds: running ? nil : 2.4,
                command: "",
                output: running ? "" : "Done.",
                isRunning: running,
                startedAt: running ? Date(timeIntervalSinceNow: -3) : nil,
                nestedSummary: nested,
                workerIdentity: identity)
            return TranscriptItem(id: "agent-\(id)", payload: .tool(call, isExpanded: false))
        }

        doc.setItems([Self.prose("before", String(repeating: "Earlier context\n\n", count: 30))], pinToBottom: true)
        doc.upsertItem(agent(1, running: true, identity: nil))
        doc.upsertItem(agent(2, running: true, ticker: "Reading a.swift", identity: gemini))
        doc.upsertItem(agent(3, running: true, ticker: "Running tests", identity: codex))
        doc.upsertItem(Self.prose("answer", "Final answer below the delegated rows."))
        view.layoutSubtreeIfNeeded()

        let originalY = try #require(Self.screenY("answer", doc, view))

        // Mid-run badge arrival on agent-1 and long ticker update on agent-2 keep heights constant.
        doc.upsertItem(agent(1, running: true, identity: claude))
        doc.upsertItem(agent(2, running: true, ticker: String(repeating: "Searching TranscriptBlocks.swift ", count: 6), identity: gemini))
        view.layoutSubtreeIfNeeded()
        #expect(abs(try #require(Self.screenY("answer", doc, view)) - originalY) < 0.5)

        // Settling all three delegates retains their model badges without shifting the answer.
        for (id, identity, failed) in [(1, claude, false), (2, gemini, true), (3, codex, false)] {
            doc.upsertItem(agent(id, running: false, failed: failed, ticker: nil, identity: identity))
            view.layoutSubtreeIfNeeded()
            #expect(abs(try #require(Self.screenY("answer", doc, view)) - originalY) < 0.5)
            if let idx = doc.indexOfItem(id: "agent-\(id)") {
                #expect(doc.layoutEngine.entries[idx].height == ToolRowHeader.height)
            }
            if let card = doc.mountedRow(forItemID: "agent-\(id)") as? ToolCardView {
                #expect(!card.modelBadgeView.isHidden)
                #expect(card.modelBadgeView.toolTip == identity.help)
            }
        }
    }

    /// A collapsed row's header mixes the prose and code fonts and carries trailing metadata.
    /// Whichever fonts a row uses, and whenever its metadata arrives, it stays one fixed
    /// line, so a command settling above an answer never moves it.
    @Test @MainActor func fontMixAndTrailingMetadataNeverChangeACollapsedRowsHeight() throws {
        let (view, doc) = Self.stabilityDoc()

        func job(_ id: Int, purpose: String, running: Bool) -> TranscriptItem {
            let call = PeekToolCall(
                id: id, name: "shell",
                detail: (purpose.isEmpty ? "make test" : "\(purpose) · make test") + " → j\(id)",
                failed: false, elapsedSeconds: running ? nil : 754, command: "make test",
                output: running ? "" : (1...40).map { "line \($0)" }.joined(separator: "\n"),
                isRunning: running, startedAt: running ? Date(timeIntervalSinceNow: -3) : nil,
                isBackgroundJob: true, purpose: purpose, jobID: "j\(id)")
            return TranscriptItem(id: "job-\(id)", payload: .tool(call, isExpanded: false))
        }

        doc.setItems([Self.prose("before", String(repeating: "Earlier context\n\n", count: 30))], pinToBottom: true)
        // One row quotes its command (code font only), the other states a purpose (both fonts).
        doc.upsertItem(job(1, purpose: "", running: true))
        doc.upsertItem(job(2, purpose: "running the tests", running: true))
        doc.upsertItem(Self.prose("answer", "Final answer below the commands."))
        view.layoutSubtreeIfNeeded()
        let originalY = try #require(Self.screenY("answer", doc, view))

        // Settling brings each row a line count and a longer clock in its trailing slots.
        for (id, purpose) in [(1, ""), (2, "running the tests")] {
            doc.upsertItem(job(id, purpose: purpose, running: false))
            view.layoutSubtreeIfNeeded()
            #expect(abs(try #require(Self.screenY("answer", doc, view)) - originalY) < 0.5)
            let idx = try #require(doc.indexOfItem(id: "job-\(id)"))
            #expect(doc.layoutEngine.entries[idx].height == ToolRowHeader.height)
            let card = try #require(doc.mountedRow(forItemID: "job-\(id)") as? ToolCardView)
            // The id and line count keep their slot and show on hover; neither moves the answer.
            #expect(card.metaLabel.isHidden)
            card.setHovered(true)
            #expect(card.metaLabel.stringValue == "j\(id) · 40 lines")
            card.setHovered(false)
            #expect(abs(try #require(Self.screenY("answer", doc, view)) - originalY) < 0.5)
            #expect(card.elapsedLabel.stringValue == "12m34s")
        }
    }

    /// Finalizing an unterminated trailing turn with `groupTools = true` must never mutate a
    /// background job launched in an earlier completed turn or move that turn's answer upward,
    /// must survive an interleaved `/btw` side turn, and must preserve `PeekToolCall`
    /// fields (`jobID`, `outputLineCount`, `streamsOutput`) on hanging main-turn tools.
    @Test @MainActor func finalizeInterruptedTurnLeavesPriorBackgroundJobAndAnswerUnmoved() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        let reducer = TranscriptEventReducer(documentView: doc)

        let longOutput = (1...120).map { "line \($0)" }.joined(separator: "\n")
        let events: [HostEvent] = [
            // Turn 1: launches a background job `j1`, outputs a completed answer, and finishes cleanly.
            .turnStarted(prompt: "Start background server", isSide: false, runID: "r1"),
            .toolStarted(
                callID: "bg1", parentCallID: "", name: "shell",
                detail: "serve → j1", command: "serve", purpose: "Start server", isBackgroundJob: true),
            .toolSummary(
                callID: "bg1", parentCallID: "", name: "shell",
                detail: "serve → j1", command: "serve", failed: false, elapsedSeconds: 0.2,
                error: "", result: "[j1] running", isBackgroundJob: true, toolKind: "shell"),
            .message(markdown: "Server started in background."),
            .turnEnded(status: .complete, error: nil),
            // Turn 2: starts a hanging tool with streamed output + job metadata, then runs a
            // completed `/btw` side turn before crashing without a main `.turnEnded`.
            .turnStarted(prompt: "Run migration", isSide: false, runID: "r2"),
            .toolStarted(
                callID: "c2", parentCallID: "", name: "shell",
                detail: "migrate → j2", command: "migrate", purpose: "Migrate DB", isBackgroundJob: true),
            .commandOutput(callID: "c2", command: "migrate", output: longOutput),
            .turnStarted(prompt: "Quick question", isSide: true, runID: "s1"),
            .toolStarted(
                callID: "side-1", parentCallID: "", name: "shell",
                detail: "ls", command: "ls", purpose: "Check files"),
            .toolSummary(
                callID: "side-1", parentCallID: "", name: "shell",
                detail: "ls", command: "ls", failed: false, elapsedSeconds: 0.1,
                error: "", result: "ok", isBackgroundJob: false, toolKind: "shell"),
            .message(markdown: "Side answer."),
            .turnEnded(status: .complete, error: nil),
        ]

        let prepared = TranscriptEventReducer.prepareHistory(events, showThinking: false, preproject: false)
        reducer.loadPreparedHistory(prepared, showThinking: false)
        scrollView.layoutSubtreeIfNeeded()

        #expect(reducer.hasOpenMainTurn)
        let answerID = try #require(doc.items.first(where: { item in
            if case .prose(let md, _, _, _, _, _) = item.payload {
                return md.contains("Server started in background.")
            }
            return false
        })?.id)
        let answerIndex = try #require(doc.indexOfItem(id: answerID))
        let answerYBefore = doc.layoutEngine.entries[answerIndex].yOffset
        let bg1BeforeCall: PeekToolCall
        if case .tool(let call, _) = doc.rawItems.first(where: { $0.id == "call-bg1" })?.payload {
            bg1BeforeCall = call
        } else {
            Issue.record("Expected Turn 1 background job call-bg1 before finalize")
            return
        }

        reducer.finalizeInterruptedTurn(reveal: false)
        scrollView.layoutSubtreeIfNeeded()

        #expect(!reducer.hasOpenMainTurn)
        // Turn 1's answer never moves upward (and stays at the exact same Y offset).
        let answerIndexAfter = try #require(doc.indexOfItem(id: answerID))
        #expect(doc.layoutEngine.entries[answerIndexAfter].yOffset == answerYBefore)

        // Turn 1's background job row above Turn 1's answer is completely untouched (`failed == false`).
        if case .tool(let bgCall, _) = doc.rawItems.first(where: { $0.id == "call-bg1" })?.payload {
            #expect(bgCall == bg1BeforeCall)
            #expect(!bgCall.failed)
            #expect(bgCall.jobID == "j1")
        } else {
            Issue.record("Expected Turn 1 background job call-bg1")
        }

        // Turn 2's hanging tool was NOT wiped by the `/btw` side turn, is marked failed,
        // and preserves `jobID` and `outputLineCount`.
        if case .tool(let c2Call, _) = doc.rawItems.first(where: { $0.id == "call-c2" })?.payload {
            #expect(!c2Call.isRunning && c2Call.failed)
            #expect(c2Call.jobID == "j2")
            #expect(c2Call.outputLineCount == 120)
        } else {
            Issue.record("Expected Turn 2 hanging tool call-c2")
        }

        // Side turn's completed tool stays non-failed.
        if case .tool(let sideCall, _) = doc.rawItems.first(where: { $0.id == "call-side-1" })?.payload {
            #expect(!sideCall.failed)
        } else {
            Issue.record("Expected side turn tool call-side-1")
        }

        let statuses = doc.items.compactMap { item -> PeekTurn.Status? in
            if case .status(let status) = item.payload { return status }
            return nil
        }
        #expect(statuses == [.interrupted])
    }

    /// Scrolling up from the bottom while offscreen rows above are still unmeasured (or while
    /// a width rewrap is settling) must stay unpinned and keep visible answer text stationary
    /// when background measuring catches up.
    @Test @MainActor func scrollingUpFromBottomAndOffscreenRemeasuringNeverSnapsBackOrMovesVisibleText() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.setItems(Self.longTranscript(80), pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView

        // Trigger a width change so rows above the viewport are unmeasured and width-settling is active.
        scrollView.frame.size.width = 560
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.isWidthSettling)
        #expect(doc.layoutEngine.entries.contains { !$0.isMeasured })

        let bottomY = clip.bounds.origin.y
        #expect(bottomY > 800)

        // Simulate a user live scroll upward starting slightly past bottom (overshoot) and
        // landing mid-transcript.
        doc.handleWillStartLiveScroll()
        clip.scroll(to: CGPoint(x: 0, y: bottomY + 6))
        doc.handleBoundsDidChange()
        clip.scroll(to: CGPoint(x: 0, y: bottomY * 0.5))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()
        #expect(doc.following.mode == .userScrolledUp)

        let visibleRange = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let trackedID = doc.items[visibleRange.lowerBound + 1].id
        let beforeScreenY = try #require(Self.screenY(trackedID, doc, scrollView))
        let beforeOriginY = clip.bounds.origin.y

        // Background offscreen measuring catches up on rows above the viewport: must NOT snap
        // back to bottom and must keep visible answer text pixel-stationary.
        let measured = doc.measureOffscreenRows(budget: 10)
        #expect(measured > 0)
        #expect(doc.following.mode == .userScrolledUp)
        #expect(!doc.following.isNearBottom(doc.contentDistanceFromBottom(in: scrollView)))
        #expect(abs(clip.bounds.origin.y - beforeOriginY) < bottomY * 0.4)
        let afterScreenY = try #require(Self.screenY(trackedID, doc, scrollView))
        #expect(abs(afterScreenY - beforeScreenY) <= 0.5)
    }

    /// Live streaming with `showThinking = true` and `autoExpand = [.edits]` keeps interim notes
    /// visible across thinking separators via stretch-level auto-expand and never moves visible
    /// answer text upward once the final answer lands below.
    @Test @MainActor func liveStreamingWithThinkingOnAndAutoExpandEditsNeverMovesAnswerUpward() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = true
        doc.showThinking = true
        doc.autoExpand = [.edits]
        let reducer = TranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Interim note before reading."), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "r1", parentCallID: "", name: "read_file", detail: "a.swift",
                command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                isBackgroundJob: false),
            reveal: false)
        reducer.apply(.thinking(text: "Analyzing the file before editing.", elapsedSeconds: 0.4), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift",
                command: "", failed: false, elapsedSeconds: 0.2, error: "", result: "edited",
                isBackgroundJob: false),
            reveal: false)
        reducer.apply(.thinking(text: "Checking one more detail after editing.", elapsedSeconds: 0.3), reveal: false)
        reducer.apply(.message(markdown: "Interim note after editing."), reveal: false)
        reducer.apply(
            .toolSummary(
                callID: "r2", parentCallID: "", name: "read_file", detail: "b.swift",
                command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok",
                isBackgroundJob: false),
            reveal: false)

        // Both interim notes stay visibly projected across the thinking separators.
        let noteExcerpts = doc.items.compactMap { item -> String? in
            if case .narration(let note) = item.payload { return note.excerpt }
            return nil
        }
        #expect(noteExcerpts.contains("Interim note before reading."))
        #expect(noteExcerpts.contains("Interim note after editing."))

        // Stream the final answer below; once visible, completing the turn never moves it upward.
        doc.beginStreamingMessage(id: "final-ans")
        doc.appendStreamingDelta("First paragraph of the final answer.\n\n", reveal: false)
        scrollView.layoutSubtreeIfNeeded()
        let firstAnswerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let answerYBefore = try #require(Self.screenY(firstAnswerID, doc, scrollView))

        doc.appendStreamingDelta("Second paragraph of the final answer.\n\n", reveal: false)
        doc.finishStreamingMessage(reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)
        scrollView.layoutSubtreeIfNeeded()

        let answerYAfter = try #require(Self.screenY(firstAnswerID, doc, scrollView))
        #expect(answerYAfter >= answerYBefore - 0.5)
    }

    /// An opened shell command streaming many lines that settles to a shorter failure while
    /// answer text is visible below must hold its height so visible answer text never moves up.
    @Test @MainActor func openedLiveCommandSettlingAboveVisibleAnswerNeverMovesAnswerUp() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        let sixLines = (1...6).map { "step \($0) compiling module" }.joined(separator: "\n")
        let running = PeekToolCall(
            id: 1, name: "shell", detail: "make build", failed: false,
            elapsedSeconds: nil, command: "make build", output: sixLines,
            isRunning: true, startedAt: Date(timeIntervalSinceNow: -60))
        var items = (0..<16).map { Self.prose("filler-\($0)", "Earlier paragraph \($0) with enough text to fill the viewport.") }
        items.append(TranscriptItem(id: "call-cmd", payload: .tool(running, isExpanded: true), spacingAfter: 5))
        items.append(Self.prose("answer", "The build completed cleanly."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()

        let cmdIdx = try #require(doc.indexOfItem(id: "call-cmd"))
        let liveHeight = doc.layoutEngine.entries[cmdIdx].height
        #expect(liveHeight > ToolRowHeader.height * 3)
        let answerYBefore = try #require(Self.screenY("answer", doc, scrollView))

        // Settling to one line of output (shorter than the six it streamed) must hold height.
        let failed = PeekToolCall(
            id: 1, name: "shell", detail: "make build", failed: false,
            elapsedSeconds: 4, command: "make build", output: "FAILED target",
            isRunning: false, exitCode: 1)
        doc.upsertItem(TranscriptItem(id: "call-cmd", payload: .tool(failed, isExpanded: true), spacingAfter: 5))
        doc.layoutSubtreeIfNeeded()

        #expect(doc.shrinkHolds.isHolding("call-cmd"))
        #expect(doc.layoutEngine.entries[cmdIdx].height == liveHeight)
        #expect(try #require(Self.screenY("answer", doc, scrollView)) >= answerYBefore - 0.5)
    }

    /// With a neighbour to fold into, a failing command must wait rather than vanish into the
    /// group above visible answer text.
    @Test @MainActor func failingCommandWithANeighbourNeverPullsVisibleAnswerUp() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.groupTools = true
        doc.cardHolds.minimumLiveCardSeconds = 5
        doc.cardHolds.foldQuietSeconds = 2
        let lines = (1...6).map { "step \($0)" }.joined(separator: "\n")
        func command(running: Bool) -> TranscriptItem {
            TranscriptItem(id: "call-cmd", payload: .tool(PeekToolCall(
                id: 2, name: "shell", detail: "make build", failed: false,
                elapsedSeconds: running ? nil : 4, command: "make build", output: lines,
                isRunning: running, startedAt: Date(timeIntervalSinceNow: -60),
                exitCode: running ? nil : 1), isExpanded: false), spacingAfter: 5)
        }
        var items = (0..<16).map { Self.prose("filler-\($0)", "Earlier paragraph \($0) with enough text.") }
        items.append(TranscriptItem(id: "call-read", payload: .tool(PeekToolCall(
            id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: ""),
            isExpanded: false), spacingAfter: 5))
        items.append(command(running: true))
        items.append(Self.prose("answer", "The build is still going."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let before = try #require(Self.screenY("answer", doc, scrollView))

        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.upsertItem(command(running: false), reveal: true)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(Self.screenY("answer", doc, scrollView)) >= before - 0.5)
        doc.flushHeldOpenToolFolds()
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(Self.screenY("answer", doc, scrollView)) >= before - 0.5)
    }

    /// An edit that opened live with its diff must keep its height when its summary and turn
    /// end arrive while answer prose is visible below it.
    @Test @MainActor func openLiveEditRowSettlingNeverMovesVisibleAnswerUp() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.autoExpand = [.edits]
        doc.setItems((0..<12).map { Self.prose("filler-\($0)", "Earlier paragraph \($0) with enough text.") },
                     pinToBottom: true)

        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Patch file", isSide: false, runID: "r1"), reveal: false, isLive: true)
        reducer.apply(.editPreview(callID: "e1", path: "app.swift", text: "+let a = 1\n+let b = 2\n+let c = 3", kind: "edit"),
                      reveal: false, isLive: true)
        reducer.apply(.editCompleted(
            callID: "e1", parentCallID: "", path: "app.swift", operation: "edit",
            patch: "-let a = 0\n+let a = 1\n+let b = 2\n+let c = 3", added: 3, removed: 1, truncated: false),
            reveal: false, isLive: true)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.isItemExpanded(id: "call-e1"))
        let editIdx = try #require(doc.indexOfItem(id: "call-e1"))
        let openHeight = doc.layoutEngine.entries[editIdx].height

        doc.beginStreamingMessage(id: "ans")
        doc.appendStreamingDelta("Patched the constants.\n\n", reveal: false)
        scrollView.layoutSubtreeIfNeeded()
        let ansID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        // The view is pinned and the turn's closing rows scroll it, so compare the answer's
        // place in the document: a row above it shrinking would lower that.
        let answerYBefore = try #require(doc.indexOfItem(id: ansID).map { doc.layoutEngine.entries[$0].yOffset })

        reducer.apply(.toolSummary(
            callID: "e1", parentCallID: "", name: "edit_file", detail: "app.swift", command: "",
            failed: false, elapsedSeconds: 0.2, error: "", result: "ok", isBackgroundJob: false),
            reveal: false, isLive: true)
        doc.finishStreamingMessage(reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false, isLive: true)
        doc.flushHeldOpenToolFolds()
        scrollView.layoutSubtreeIfNeeded()

        let settledIdx = try #require(doc.indexOfItem(id: "call-e1"))
        #expect(doc.isItemExpanded(id: "call-e1"))
        #expect(abs(doc.layoutEngine.entries[settledIdx].height - openHeight) < 0.5)
        let answerYAfter = try #require(doc.indexOfItem(id: ansID).map { doc.layoutEngine.entries[$0].yOffset })
        #expect(answerYAfter >= answerYBefore - 0.5)
    }

    /// Chrome above the transcript appearing or going away (the active agents strip, the
    /// attention banner) moves the viewport's top edge. A reader scrolled up in the
    /// transcript keeps the text where it is in the window, both ways.
    @Test @MainActor func chromeAboveTheTranscriptNeverMovesTextForAReaderScrolledUp() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.borderless], backing: .buffered, defer: true)
        defer { withExtendedLifetime(window) {} }
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 720, height: 480))
        window.contentView = container
        container.addSubview(scrollView)
        scrollView.frame = container.bounds
        doc.setItems((0..<60).map { Self.prose("p-\($0)", "Paragraph \($0) of a long finished answer.") },
                     pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()

        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: 400))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.layoutSubtreeIfNeeded()
        #expect(!doc.following.followsBottom)

        // Distance of a row below the window's top edge.
        func windowY(_ id: String) throws -> CGFloat {
            let rowY = try #require(Self.screenY(id, doc, scrollView))
            return (window.frame.height - scrollView.convert(scrollView.bounds, to: nil).maxY) + rowY
        }
        let rowID = "p-30"
        let before = try windowY(rowID)

        // A 36pt strip appears above: the top edge drops, the bottom edge stays.
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 444)
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(try windowY(rowID) - before) <= 0.5)

        // It goes away again (the next turn starts): nothing moves up.
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(try windowY(rowID) - before) <= 0.5)

        // The composer growing moves the bottom edge only, and the origin stays put.
        let origin = scrollView.contentView.bounds.origin.y
        scrollView.frame = CGRect(x: 0, y: 40, width: 720, height: 440)
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(scrollView.contentView.bounds.origin.y - origin) <= 0.5)
        #expect(abs(try windowY(rowID) - before) <= 0.5)
    }

    /// A parked transcript (`releaseCachesForParking`) lets go of its row views and spares, and
    /// mounts nothing while off screen. Back in a window the same rows mount where they were,
    /// with the same text, and a row held taller above the answer is still held.
    @Test @MainActor func parkedTranscriptRemountsTheSameRowsInPlace() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        var items = Self.longTranscript(30)
        items.append(TranscriptItem(id: "call-t", payload: .tool(Self.liveShell(running: true), isExpanded: true), spacingAfter: 5))
        items.append(Self.prose("answer", "The build passed and the tests are green."))
        doc.setItems(items, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        doc.upsertItem(TranscriptItem(id: "call-t", payload: .tool(Self.liveShell(running: false), isExpanded: true), spacingAfter: 5))
        doc.layoutSubtreeIfNeeded()
        #expect(doc.shrinkHolds.isHolding("call-t"))

        func text(_ id: String) -> String? {
            doc.mountedRow(forItemID: id)?.primaryTextView?.textContentStorage.attributedString?.string
        }
        let mountedIDs = doc.items.map(\.id).filter { doc.mountedRow(forItemID: $0) != nil }
        try #require(mountedIDs.contains("answer"))
        let texts = mountedIDs.map(text)
        let frames = mountedIDs.map { doc.mountedRow(forItemID: $0)?.frame }
        let screen = try mountedIDs.map { try #require(Self.screenY($0, doc, scrollView)) }
        let origin = scrollView.contentView.bounds.origin
        let height = doc.layoutEngine.totalHeight

        doc.releaseCachesForParking()
        #expect(doc.isParkedUnmounted)
        #expect(doc.mountedRowCount == 0)
        #expect(doc.reusePoolCount == 0)
        #expect(doc.subviews.allSatisfy { !($0 is any TranscriptRowHosting) })
        // The rows that were on screen keep their parsed text; it is all a remount needs.
        #expect(doc.attributedCache.value(for: "answer") != nil)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.mountedRowCount == 0, "nothing mounts while parked off screen")

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { scrollView.removeFromSuperview(); window.close() }
        window.contentView?.addSubview(scrollView)
        #expect(!doc.isParkedUnmounted)
        #expect(doc.items.map(\.id).filter { doc.mountedRow(forItemID: $0) != nil } == mountedIDs)
        #expect(mountedIDs.map(text) == texts)
        for (id, frame) in zip(mountedIDs, frames) {
            let now = try #require(doc.mountedRow(forItemID: id)?.frame)
            let was = try #require(frame)
            #expect(abs(now.minY - was.minY) < 0.5 && abs(now.height - was.height) < 0.5, "\(id) resized")
        }
        for (id, y) in zip(mountedIDs, screen) {
            #expect(abs(try #require(Self.screenY(id, doc, scrollView)) - y) < 0.5, "\(id) moved")
        }
        #expect(scrollView.contentView.bounds.origin == origin)
        #expect(abs(doc.layoutEngine.totalHeight - height) < 0.5)
        #expect(doc.shrinkHolds.isHolding("call-t"))
    }

    /// Spare row views are capped per kind, so a tall viewport emptied all at once doesn't keep
    /// every row it had mounted.
    @Test @MainActor func reusePoolKeepsOnlyAFewSparesPerKind() {
        let (scrollView, doc) = Self.stabilityDoc()
        scrollView.frame.size.height = 20_000
        scrollView.layoutSubtreeIfNeeded()
        doc.setItems((0..<120).map { Self.prose("p-\($0)", "Paragraph \($0).") }, pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.mountedRowCount > TranscriptDocumentView.reusePoolLimitPerKind)
        doc.setItems([], pinToBottom: false)
        #expect(doc.mountedRowCount == 0)
        #expect(doc.reusePoolCount == TranscriptDocumentView.reusePoolLimitPerKind)
    }

    @Test @MainActor func wideFigureResizeKeepsProseBelowStableWhenHeightUnchanged() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wide-peek-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func savePNG(_ name: String) throws -> URL {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 900, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let url = folder.appendingPathComponent(name)
            try #require(rep.representation(using: .png, properties: [:])).write(to: url)
            return url
        }
        let beforeURL = try savePNG("before.png")
        let afterURL = try savePNG("after.png")

        let (scrollView, doc) = Self.stabilityDoc()
        let typography = Typography.shared.snapshot
        let target = PeekTarget(sessionID: "saved", title: "Saved", subtitle: nil, directory: "/tmp",
                                turnsHint: nil, updatedDate: nil, isOpen: false, paneID: nil, info: nil)
        let width = TranscriptDocumentView.readingMeasures(for: typography).prose + 700
        let placement = PeekPlacement.sidebar(target: target, totalWidth: width, trailingReserve: 0,
                                              canSplit: true, canCover: true, typography: typography)
        #expect(placement.leadingReserve > 0)
        scrollView.frame = CGRect(x: 0, y: 0, width: width, height: 900)
        scrollView.layoutSubtreeIfNeeded()
        let compare = "view: side-by-side\nBefore: \(beforeURL.path)\nAfter: \(afterURL.path)"
        doc.setItems([
            TranscriptItem(id: "cmp", payload: .codeBlock(
                language: "compare", code: compare, fullCopyCode: compare, showHeader: true, groupID: nil)),
            Self.prose("answer", String(repeating: "Answer text that stays steady across Peek slides. ", count: 8)),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()
        let initialY = try #require(Self.screenY("answer", doc, scrollView))
        let initialCmpH = try #require(doc.mountedRow(forItemID: "cmp")).frame.height
        // At rest the comparison sits cleanly inside proseWidth, so sliding Peek open beside
        // the conversation keeps both the comparison and answer below rock-solid.
        for progress: CGFloat in [0.5, 1, 0.5, 0] {
            scrollView.frame.size.width = width - placement.leadingReserve * progress
            scrollView.layoutSubtreeIfNeeded()
            #expect(abs(try #require(doc.mountedRow(forItemID: "cmp")).frame.height - initialCmpH) < 0.5)
            #expect(abs(try #require(Self.screenY("answer", doc, scrollView)) - initialY) < 0.5)
        }
    }

    /// A wide-strip comparison defaults to stacked from the start and keeps prose below it steady.
    @Test @MainActor func stackedStripComparisonReservesHeightBeforeDecode() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("strip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func saveStrip(_ name: String) throws -> URL {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1580, pixelsHigh: 320, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let url = folder.appendingPathComponent(name)
            try #require(rep.representation(using: .png, properties: [:])).write(to: url)
            return url
        }
        let a = try saveStrip("running.png")
        let b = try saveStrip("finished.png")
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        let compare = "Running: \(a.path)\nFinished: \(b.path)"
        doc.setItems([
            TranscriptItem(id: "strip", payload: .codeBlock(
                language: "compare", code: compare, fullCopyCode: compare, showHeader: true, groupID: nil)),
            Self.prose("answer", "While it runs you see a spinner."),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()
        let row = try #require(doc.mountedRow(forItemID: "strip") as? FigureRowView)
        #expect(row.comparison?.arrangement == .stacked)
        let answerY = doc.layoutEngine.entries[1].yOffset
        let rowHeight = row.frame.height
        try await Task.sleep(for: .milliseconds(100))
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.layoutEngine.entries[1].yOffset == answerY)
        #expect(row.frame.height == rowHeight)
    }

    /// A long quoted prompt lands already clamped so answer text below it never moves up on
    /// its own; only the reader's Show more / Show less click resizes the prompt row.
    @Test @MainActor func longQuotedPromptArrivesClampedAndOnlyReaderToggleMovesAnswer() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        let longLines = (1...10).map { "Quoted line \($0): enough text to overflow three lines." }.joined(separator: "\n")
        let quote = try #require(ComposerQuote(text: longLines, origin: .reply, turnPrompt: "review the layout"))
        let prompt = ComposerQuote.prompt("sounds good", about: [quote])

        doc.setItems([
            TranscriptItem(id: "p", payload: .prompt(label: "", text: prompt, isSide: false)),
            Self.prose("answer", "First line of the answer."),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()

        let row = try #require(doc.mountedRow(forItemID: "p") as? PromptRowView)
        let quoteView = try #require(row.quoteStack.quoteViews.first)
        #expect(quoteView.isClamped)
        let clampedHeight = row.frame.height
        let initialAnswerY = doc.layoutEngine.entries[1].yOffset

        // More prose streaming below never resizes the prompt or moves the answer up.
        doc.setItems([
            TranscriptItem(id: "p", payload: .prompt(label: "", text: prompt, isSide: false)),
            Self.prose("answer", "First line of the answer.\n\nSecond paragraph streaming in."),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(row.frame.height - clampedHeight) < 0.5)
        #expect(abs(doc.layoutEngine.entries[1].yOffset - initialAnswerY) < 0.5)

        // Clicking Show more expands the quote; clicking Show less shrinks it cleanly back.
        let hitPoint = doc.superview!.convert(
            quoteView.toggleButton.convert(
                CGPoint(x: quoteView.toggleButton.bounds.midX, y: quoteView.toggleButton.bounds.midY), to: nil),
            from: nil)
        #expect(doc.hitTest(hitPoint) === quoteView.toggleButton)

        quoteView.toggleButton.performClick(nil)
        scrollView.layoutSubtreeIfNeeded()
        #expect(!quoteView.isClamped)
        #expect(row.frame.height > clampedHeight + 40)
        #expect(doc.layoutEngine.entries[1].yOffset > initialAnswerY + 40)

        quoteView.toggleButton.performClick(nil)
        scrollView.layoutSubtreeIfNeeded()
        #expect(quoteView.isClamped)
        #expect(abs(row.frame.height - clampedHeight) < 0.5)
        #expect(abs(doc.layoutEngine.entries[1].yOffset - initialAnswerY) < 0.5)
    }

    /// Once an expanded shell command fills its rolling tail window, further output and settling
    /// never grow or shrink the row or pull prose below it upward.
    @Test @MainActor func expandedRunningCommandKeepsSteadyHeightOnceWindowFills() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.foldsFinishedWork = false
        doc.groupTools = false
        func makeCall(lines: Int, running: Bool, envelope: String = "") -> PeekToolCall {
            let body = (1...lines).map { "tests/test_suite.py::test_\($0) PASSED" }.joined(separator: "\n")
            let output = envelope.isEmpty ? body : "\(body)\n\(envelope)"
            return PeekToolCall(
                id: 1, name: "shell", detail: "pytest", failed: false,
                elapsedSeconds: running ? nil : 4.2, command: "pytest -q tests/test_suite.py",
                output: output, isRunning: running, startedAt: Date(), purpose: "running tests",
                outputLineCount: lines)
        }
        doc.setItems([
            TranscriptItem(id: "call-1", payload: .tool(makeCall(lines: CommandCard.windowLines + 4, running: true), isExpanded: true), spacingAfter: 8),
            Self.prose("answer", "Checking the output below."),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()

        let baselineHeight = try #require(doc.mountedRow(forItemID: "call-1")).frame.height
        let baselineAnswerY = try #require(Self.screenY("answer", doc, scrollView))

        // Streaming more lines stays in the rolling tail window without resizing or shifting prose.
        for count in [CommandCard.windowLines + 10, CommandCard.windowLines + 40] {
            doc.upsertItem(TranscriptItem(
                id: "call-1",
                payload: .tool(makeCall(lines: count, running: true), isExpanded: true),
                spacingAfter: 8))
            scrollView.layoutSubtreeIfNeeded()
            let height = try #require(doc.mountedRow(forItemID: "call-1")).frame.height
            let answerY = try #require(Self.screenY("answer", doc, scrollView))
            #expect(abs(height - baselineHeight) < 0.5)
            #expect(answerY >= baselineAnswerY - 0.5)
        }

        // Settling with a job envelope stripped keeps the exact same height and keeps prose steady.
        doc.upsertItem(TranscriptItem(
            id: "call-1",
            payload: .tool(makeCall(lines: CommandCard.windowLines + 40, running: false, envelope: "[j1 · exit 0 · 4.2s]"), isExpanded: true),
            spacingAfter: 8))
        scrollView.layoutSubtreeIfNeeded()
        let settledHeight = try #require(doc.mountedRow(forItemID: "call-1")).frame.height
        let settledAnswerY = try #require(Self.screenY("answer", doc, scrollView))
        #expect(abs(settledHeight - baselineHeight) < 0.5)
        #expect(settledAnswerY >= baselineAnswerY - 0.5)
    }

    /// A 3-image slideshow comparison reserves its full stage + filmstrip height before decode
    /// and never moves prose below it when images load or when the reader steps slides.
    @Test @MainActor func multiImageSlideshowReservesHeightBeforeDecodeAndAcrossSteps() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("slide-stab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func saveShot(_ name: String) throws -> URL {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1440, pixelsHigh: 900, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let url = folder.appendingPathComponent(name)
            try #require(rep.representation(using: .png, properties: [:])).write(to: url)
            return url
        }
        let a = try saveShot("now.png")
        let b = try saveShot("a.png")
        let c = try saveShot("b.png")
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 760)
        scrollView.layoutSubtreeIfNeeded()
        let compare = "Current: \(a.path)\nOption A: \(b.path)\nOption B: \(c.path)"
        doc.setItems([
            TranscriptItem(id: "slides", payload: .codeBlock(
                language: "compare", code: compare, fullCopyCode: compare, showHeader: true, groupID: nil)),
            Self.prose("answer", "Prose below a 3-image slideshow stays put."),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()
        let row = try #require(doc.mountedRow(forItemID: "slides") as? FigureRowView)
        let view = try #require(row.comparison)
        #expect(view.arrangement == .slideshow)
        let answerY = doc.layoutEngine.entries[1].yOffset
        let rowHeight = row.frame.height
        try await Task.sleep(for: .milliseconds(100))
        view.step(1, animated: false)
        view.step(1, animated: false)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.layoutEngine.entries[1].yOffset == answerY)
        #expect(row.frame.height == rowHeight)
    }

    /// In a narrow split (~335pt), hovering a right-aligned prompt never changes row height,
    /// never covers the bubble's text, and never moves the answer below it.
    @Test @MainActor func hoveringNarrowPromptNeverChangesHeightOrMovesAnswer() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        scrollView.frame = CGRect(x: 0, y: 0, width: 335, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        doc.promptStyle = .rightPill
        doc.menus.onEditTurn = { _, _ in }
        doc.menus.onBranchFromTurn = { _ in }

        let prompt = "Fix percentage discounts so a 25% discount applies across every order line"
        doc.reloadHistory {
            doc.beginStreamingTurn(prompt: prompt, isSide: false, turnID: "t1", forcePin: false, reveal: false)
            doc.beginStreamingMessage(id: "m1")
            doc.appendStreamingDelta("Updated the discount calculation.", reveal: false)
            doc.finishStreamingTurn(status: .complete, reveal: false)
        }
        doc.applyTreeSnapshot(TranscriptTreeSnapshot(
            activePromptTurnIDs: ["t1"],
            activeHeadTurnID: "t1",
            siblingInfoByTurnID: [:],
            turnNumberByID: ["t1": 1],
            isBusy: false))
        scrollView.layoutSubtreeIfNeeded()

        let promptRow = try #require(doc.subviews.compactMap { $0 as? PromptRowView }.first)
        let answerIndex = try #require(doc.items.firstIndex { $0.kind == .prose })
        let initialPromptHeight = promptRow.frame.height
        let initialAnswerY = doc.layoutEngine.entries[answerIndex].yOffset

        #expect(!promptRow.hasOpaqueActionBackdrop)
        #expect(!promptRow.actionBarFrame.intersects(promptRow.surfaceFrame))
        #expect(promptRow.actionBarFrame.minY == promptRow.surfaceFrame.maxY)

        promptRow.setHovered(true)
        scrollView.layoutSubtreeIfNeeded()
        #expect(promptRow.frame.height == initialPromptHeight)
        #expect(doc.layoutEngine.entries[answerIndex].yOffset == initialAnswerY)

        promptRow.setHovered(false)
        scrollView.layoutSubtreeIfNeeded()
        #expect(promptRow.frame.height == initialPromptHeight)
        #expect(doc.layoutEngine.entries[answerIndex].yOffset == initialAnswerY)
    }

    /// Answered-question prompt rows render with `PromptAnswerStack`, keep stable height
    /// across hover/re-layout so prose below never shifts, and reset cleanly on reuse.
    @Test @MainActor func answeredQuestionPromptRowStaysStableAndResetsOnReuse() throws {
        let (scrollView, doc) = Self.stabilityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.promptStyle = .rightPill
        doc.menus.onEditTurn = { _, _ in }

        let prompt = AnsweredQuestion.format([
            AnsweredQuestion(header: "Store", question: "Which store should the cache use?", picked: ["SQLite"]),
            AnsweredQuestion(header: "Checks", question: "Which checks should run?", picked: ["Lint", "Types"]),
            AnsweredQuestion(header: "Rollout", question: "Roll it out now?", skipped: true),
        ])
        doc.reloadHistory {
            doc.beginStreamingTurn(prompt: prompt, isSide: false, turnID: "t1", forcePin: false, reveal: false)
            doc.beginStreamingMessage(id: "m1")
            doc.appendStreamingDelta("Using SQLite with lint and type checks.", reveal: false)
            doc.finishStreamingTurn(status: .complete, reveal: false)
        }
        scrollView.layoutSubtreeIfNeeded()

        let promptRow = try #require(doc.subviews.compactMap { $0 as? PromptRowView }.first)
        let answerIndex = try #require(doc.items.firstIndex { $0.kind == .prose })
        #expect(!promptRow.answerStack.isHidden)
        #expect(promptRow.textView.isHidden)
        #expect(promptRow.answerStack.pairViews.prefix(3).count == 3)
        #expect(promptRow.answerStack.pairViews[1].pillViews.prefix(2).count == 2)
        // The question alone: its topic only labels it for the agent.
        #expect(promptRow.answerStack.pairViews[1].questionView.textContentStorage.attributedString?.string == "Which checks should run?")

        let initialHeight = promptRow.frame.height
        let initialAnswerY = doc.layoutEngine.entries[answerIndex].yOffset
        promptRow.setHovered(true)
        scrollView.layoutSubtreeIfNeeded()
        #expect(promptRow.frame.height == initialHeight)
        #expect(doc.layoutEngine.entries[answerIndex].yOffset == initialAnswerY)

        // Reusing the row for a normal prompt clears the answer stack completely.
        promptRow.resetForTranscriptReuse()
        #expect(promptRow.answerStack.isHidden)

        // All prompt styles lay out answered questions cleanly without shifting prose below.
        for style in PromptStyle.allCases {
            doc.promptStyle = style
            doc.reloadHistory {
                doc.beginStreamingTurn(prompt: prompt, isSide: false, turnID: "t-\(style.rawValue)", forcePin: false, reveal: false)
                doc.beginStreamingMessage(id: "m-\(style.rawValue)")
                doc.appendStreamingDelta("Done.", reveal: false)
                doc.finishStreamingTurn(status: .complete, reveal: false)
            }
            scrollView.layoutSubtreeIfNeeded()
            let styledRow = try #require(doc.subviews.compactMap { $0 as? PromptRowView }.first)
            #expect(!styledRow.answerStack.isHidden)
            #expect(styledRow.frame.height > 40)
        }
    }
}
