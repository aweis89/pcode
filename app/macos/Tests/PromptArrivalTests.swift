import AppKit
import QuartzCore
import Testing
@testable import Pcode

/// A sent prompt comes into the transcript whole, and once.
@Suite(.serialized) @MainActor struct PromptArrivalTests {
    private static func liveDoc(
        pace: StreamingPaceMode = .typed
    ) -> (doc: TranscriptDocumentView, controller: LiveTranscriptController, window: NSWindow) {
        let view = TranscriptScrollView(
            typography: .shared, theme: TranscriptTheme.make(background: .black, foreground: .white))
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let controller = LiveTranscriptController(retryInterval: 60, resolveShowThinking: { _, _ in false })
        controller.attach(sessionID: nil, hostID: nil, documentView: view.transcriptDocumentView)
        // Attaching applies the saved settings.
        view.transcriptDocumentView.reveals.paceMode = pace
        return (view.transcriptDocumentView, controller, window)
    }

    private static func arrival(_ doc: TranscriptDocumentView) throws -> CAAnimation? {
        let id = try #require(doc.items.first { $0.kind == .prompt }?.id)
        let row = try #require(doc.mountedRow(forItemID: id))
        #expect(row.layer?.mask == nil, "a prompt is never wiped in")
        return row.layer?.animation(forKey: CALayer.promptArrivalKey)
    }

    @Test func aSentPromptArrivesWholeAndItsEchoCarriesOn() throws {
        let (doc, controller, window) = Self.liveDoc()
        defer { controller.detach(); window.contentView = nil }
        let text = (1...8).map { "Line \($0) of a tall prompt." }.joined(separator: "\n")
        controller.showLocalPrompt(text)
        controller.markLocalPromptsSent()
        #expect(!doc.reveals.isActive)
        let standIn = try #require(try Self.arrival(doc))
        let standInID = try #require(doc.items.first?.id)

        controller.receiveHostEvent(.turnStarted(prompt: text, isSide: false, runID: "turn-1"))
        #expect(doc.items.first?.id != standInID)
        // The new row picks up where the stand-in was, rather than popping in or starting over.
        let echo = try #require(try Self.arrival(doc))
        #expect(abs(echo.beginTime - standIn.beginTime) < 0.001)
    }

    /// The echo isn't drawn as new, but its turn is still timed for the "Worked for" row.
    @Test func aTurnThatEchoesASentPromptIsTimed() throws {
        let (doc, controller, window) = Self.liveDoc(pace: .off)
        defer { controller.detach(); window.contentView = nil }
        doc.foldsFinishedWork = false
        controller.showLocalPrompt("Fix it")
        controller.markLocalPromptsSent()
        controller.receiveHostEvent(.turnStarted(prompt: "Fix it", isSide: false, runID: "turn-1"))
        doc.appendCompleteMessage(id: "note", markdown: "Looking first.")
        for id in 1...2 {
            doc.upsertItem(.init(
                id: "call-\(id)",
                payload: .tool(PeekToolCall(
                    id: id, name: "shell", detail: "ls", failed: false, elapsedSeconds: 1, command: "ls"),
                    isExpanded: false),
                spacingAfter: 5))
        }
        doc.appendCompleteMessage(id: "answer", markdown: "Done.")
        doc.finishStreamingTurn(status: .complete)
        doc.foldsFinishedWork = true
        let work = doc.items.lazy.compactMap { item in
            if case .toolGroup(let group) = item.payload { group.turnWork } else { nil }
        }.first
        #expect(try #require(work).elapsed != nil)
    }

    @Test func aPromptSentWhileScrolledUpArrivesToo() throws {
        let (doc, controller, window) = Self.liveDoc()
        defer { controller.detach(); window.contentView = nil }
        doc.setItems(
            (0..<30).map { .init(id: "note\($0)", payload: .note(text: "Row \($0)", tone: .info), spacingAfter: 12) },
            pinToBottom: true)
        doc.unpinFromBottom()
        let scroll = try #require(doc.enclosingScrollView)
        scroll.contentView.scroll(to: .zero)
        #expect(!doc.following.isNearBottom(doc.contentDistanceFromBottom(in: scroll)))
        controller.showLocalPrompt("Hello")
        #expect(try Self.arrival(doc) != nil)
        #expect(doc.following.isNearBottom(doc.contentDistanceFromBottom(in: scroll)))
    }

    @Test func aPromptAppearsAtOnceWithRevealsOff() throws {
        let (doc, controller, window) = Self.liveDoc(pace: .off)
        defer { controller.detach(); window.contentView = nil }
        controller.showLocalPrompt("Hello")
        #expect(try Self.arrival(doc) == nil)
    }

    @Test func anEchoLongAfterTheArrivalStaysPut() {
        var arrivals = PromptArrivals()
        arrivals.begin("local", at: 10)
        #expect(arrivals.start(of: "local", at: 10.1) == 10)
        arrivals.handOver("local")
        arrivals.takeOver("echo")
        #expect(arrivals.start(of: "local", at: 10.1) == nil)
        #expect(arrivals.start(of: "echo", at: 10.1) == 10)
        #expect(arrivals.start(of: "echo", at: 12) == nil)
        // A prompt that replaces nothing has nothing to carry on from.
        arrivals.takeOver("history")
        #expect(arrivals.start(of: "history", at: 10.1) == nil)
    }

    @Test func theArrivalGrowsFromItsAnchorAndOnlyFadesWithReduceMotion() throws {
        let anchor = CGPoint(x: 600, y: 80)
        let transform = CATransform3DGetAffineTransform(CALayer.promptArrivalTransform(anchor: anchor, scale: 0.97))
        let moved = anchor.applying(transform)
        #expect(abs(moved.x - anchor.x) < 0.001)
        #expect(abs(moved.y - anchor.y - Motion.promptArrivalRise) < 0.001)

        let layer = CALayer()
        func keyPaths(reduceMotion: Bool) throws -> [String?] {
            layer.playPromptArrival(
                startedAt: CACurrentMediaTime(), anchor: anchor, scale: 0.97, reduceMotion: reduceMotion)
            let group = try #require(layer.animation(forKey: CALayer.promptArrivalKey) as? CAAnimationGroup)
            return (group.animations ?? []).map { ($0 as? CABasicAnimation)?.keyPath }
        }
        #expect(try keyPaths(reduceMotion: false) == ["opacity", "transform"])
        #expect(try keyPaths(reduceMotion: true) == ["opacity"])
        // The maths above takes a row's layer to turn about its origin, as AppKit sets it up.
        let row = PromptRowView(frame: CGRect(x: 0, y: 0, width: 600, height: 80))
        #expect(row.layer?.anchorPoint == .zero)
    }

    @Test(arguments: [(PromptStyle.rightPill, true), (.leftWash, true), (.bar, false), (.band, false)])
    func onlyABubbleGrows(style: PromptStyle, grows: Bool) throws {
        let row = PromptRowView(frame: CGRect(x: 0, y: 0, width: 600, height: 80))
        _ = row.configure(
            attributedText: NSAttributedString(string: "Hello"), isSidePrompt: false, style: style,
            width: 600, theme: .make(background: .black, foreground: .white), selectedRange: nil)
        row.playArrival(startedAt: CACurrentMediaTime(), reduceMotion: false)
        let group = try #require(row.layer?.animation(forKey: CALayer.promptArrivalKey) as? CAAnimationGroup)
        let rise = try #require(group.animations?.last as? CABasicAnimation)
        let start = try #require(rise.fromValue as? CATransform3D)
        #expect((start.m11 < 1) == grows)
        #expect(start.m42 >= Motion.promptArrivalRise)

        row.frame.size.height = 1200
        row.playArrival(startedAt: CACurrentMediaTime(), reduceMotion: false)
        let tall = try #require(row.layer?.animation(forKey: CALayer.promptArrivalKey) as? CAAnimationGroup)
        let tallStart = try #require((tall.animations?.last as? CABasicAnimation)?.fromValue as? CATransform3D)
        #expect((1 - tallStart.m22) * 1200 <= Motion.promptArrivalMaxGrowth + 0.001)
    }

    @Test func theActionsHoldStillWhenTheTurnStarts() {
        func copyButtonX(turnID: String) -> CGFloat {
            let row = PromptRowView()
            _ = row.configure(
                attributedText: NSAttributedString(string: "Hello"), isSidePrompt: false, style: .rightPill,
                width: 600, theme: .make(background: .black, foreground: .white), selectedRange: nil,
                turnActions: TurnRowActions(
                    turnID: turnID, promptText: "Hello",
                    onEdit: {}, onBuildMoreMenu: turnID.isEmpty ? nil : { nil }))
            return row.copyButton.convert(row.copyButton.bounds, to: row).minX
        }
        #expect(copyButtonX(turnID: "") == copyButtonX(turnID: "turn-1"))
    }
}
