import AppKit
import QuartzCore
import Testing
@testable import Pcode

/// How the calls under the live heading come in, finish and fold away.
@Suite(.serialized) @MainActor struct ActivityMotionTests {
    private static let theme = TranscriptTheme.make(background: .black, foreground: .white)
    private static var motionAllowed: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private static func call(_ id: Int, running: Bool, result: String = "") -> PeekToolCall {
        PeekToolCall(
            id: id, name: "read_file", detail: "file\(id).swift\(result)", failed: false,
            elapsedSeconds: running ? nil : 0.2, command: "", isRunning: running,
            startedAt: running ? Date() : nil)
    }

    private static func window(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    private static func configure(_ card: ToolCardView, _ call: PeekToolCall, isExpanded: Bool = false) {
        let text = ToolCardView.attributedText(
            for: call, isExpanded: isExpanded, typography: Typography.shared.snapshot, theme: theme)
        _ = card.configure(
            call: call, isExpanded: isExpanded, attributedText: text, width: 600, theme: theme,
            selectedRange: nil, onToggle: {})
        card.frame = CGRect(x: 0, y: 0, width: 600, height: ToolRowHeader.height)
    }

    /// A row waits unseen for the text above it, then comes in whole and once.
    @Test func aCallComesInWholeWhenItsTurnComes() throws {
        let card = ToolCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        Self.configure(card, Self.call(1, running: true))
        card.setCurtainRevealProgress(0)
        #expect(card.layer?.mask != nil)
        #expect(card.layer?.animation(forKey: CALayer.rowArrivalKey) == nil)

        card.setCurtainRevealProgress(0.3)
        #expect(card.layer?.mask == nil)
        let arrival = try #require(card.layer?.animation(forKey: CALayer.rowArrivalKey) as? CAAnimationGroup)
        #expect(arrival.animations?.count == (Self.motionAllowed ? 2 : 1))

        card.layer?.removeAllAnimations()
        card.setCurtainRevealProgress(0.7)
        card.setCurtainRevealProgress(nil)
        #expect(card.layer?.animation(forKey: CALayer.rowArrivalKey) == nil)
    }

    /// A row whose reveal is over within one frame still comes in rather than popping up.
    @Test func aCallRevealedInOneStepStillComesIn() {
        let card = ToolCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        Self.configure(card, Self.call(1, running: true))
        card.setCurtainRevealProgress(0)
        card.setCurtainRevealProgress(nil)
        #expect(card.layer?.animation(forKey: CALayer.rowArrivalKey) != nil)
    }

    /// A short edit's preview becomes its call's row before it was ever drawn, or while it is
    /// still coming in. Either way the reader sees one row arrive.
    @Test func anEditGoesOnArrivingWhenItsCallTakesOver() throws {
        let view = TranscriptScrollView(typography: .shared, theme: Self.theme)
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = Self.window(view)
        defer { window.contentView = nil }
        let doc = view.transcriptDocumentView
        doc.autoExpand = []
        doc.reveals.paceMode = .typed
        doc.setPaneActive(true)
        let reducer = TranscriptEventReducer(documentView: doc)
        func preview(_ id: String) {
            reducer.apply(.editPreview(callID: id, path: "a.swift", text: "+let a = 1", kind: "edit"), reveal: true)
        }
        func handOver(_ id: String, to call: String) {
            reducer.apply(.editPreview(callID: id, path: "", text: "", kind: "", successor: call), reveal: true)
            reducer.apply(
                .toolStarted(callID: call, parentCallID: "", name: "edit_file", detail: "a.swift", command: "", purpose: ""),
                reveal: true)
        }
        func arrival(_ call: String) -> CAAnimation? {
            doc.mountedRow(forItemID: "call-\(call)")?.layer?.animation(forKey: CALayer.rowArrivalKey)
        }
        reducer.apply(.turnStarted(prompt: "Fix it", isSide: false, runID: "r1"), reveal: false)

        preview("p1")
        handOver("p1", to: "c1")
        #expect(doc.mountedRow(forItemID: "call-c1")?.layer?.mask != nil)
        for _ in 0..<60 where arrival("c1") == nil { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
        #expect(arrival("c1") != nil)

        preview("p2")
        for _ in 0..<60 where arrival("p2") == nil { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
        let started = try #require(arrival("p2")).beginTime
        handOver("p2", to: "c2")
        #expect(abs(try #require(arrival("c2")).beginTime - started) < 0.001)
    }

    @Test func reduceMotionOnlyFadesARowIn() throws {
        let layer = CALayer()
        layer.playRowArrival(reduceMotion: true)
        let arrival = try #require(layer.animation(forKey: CALayer.rowArrivalKey) as? CAAnimationGroup)
        #expect((arrival.animations as? [CABasicAnimation])?.map(\.keyPath) == ["opacity"])
    }

    /// The row itself stays put: its text dims while what it found wipes in after it.
    @Test func finishingAnimatesOnlyWhatChanged() {
        guard Self.motionAllowed else { return }
        let card = ToolCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        Self.configure(card, Self.call(1, running: true))
        Self.configure(card, Self.call(1, running: false, result: " → 120 lines"))
        #expect(card.layer?.animation(forKey: kCATransition) == nil)
        #expect(card.textView.layer?.animation(forKey: kCATransition) != nil)
        #expect(card.textView.layer?.mask?.animation(forKey: "pcode.row.wipe") != nil)

        // Nothing of it is left for the next row to use this view.
        card.resetForTranscriptReuse()
        #expect(card.textView.layer?.mask == nil)
        #expect(card.textView.layer?.animation(forKey: kCATransition) == nil)
    }

    /// The wipe is one line tall, so it would hide the output of a call opened meanwhile.
    @Test func openingACallEndsItsWipe() {
        guard Self.motionAllowed else { return }
        let card = ToolCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        let settled = Self.call(1, running: false, result: " → 120 lines")
        Self.configure(card, Self.call(1, running: true))
        Self.configure(card, settled)
        Self.configure(card, settled)
        #expect(card.textView.layer?.mask != nil, "laying the same line out again doesn't cut it short")
        Self.configure(card, settled, isExpanded: true)
        #expect(card.textView.layer?.mask == nil)
        #expect(card.textView.layer?.animation(forKey: kCATransition) == nil)
    }

    @Test func closingAHalfRevealedCardDoesNotBringItInAgain() {
        let card = ToolCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        let call = Self.call(1, running: false)
        Self.configure(card, call, isExpanded: true)
        card.setCurtainRevealProgress(0)
        card.setCurtainRevealProgress(0.5)
        Self.configure(card, call)
        card.setCurtainRevealProgress(0.6)
        #expect(card.layer?.mask == nil)
        #expect(card.layer?.animation(forKey: CALayer.rowArrivalKey) == nil)
    }

    private static func configure(
        _ card: DiffCardView, path: String = "a.swift", isPreview: Bool, elapsed: Double? = nil
    ) {
        let payload = DiffPayload(
            callID: "e", path: path, operation: "edit", patch: "+let a = 1", added: isPreview ? 0 : 1,
            removed: 0, isPreview: isPreview, truncated: false, depth: 0, toolName: "edit_file",
            elapsedSeconds: elapsed)
        _ = card.configure(
            payload: payload, isExpanded: false, attributedPatch: NSAttributedString(), width: 600,
            naturalWidth: 600, typography: Typography.shared.snapshot, theme: theme, documentView: nil,
            selectedRange: nil, onToggle: {})
    }

    /// `(preview)` goes before `+1 −1` takes its place, and nothing of it is left behind.
    @Test func anAppliedEditSwapsOnlyTheWordsAfterItsPath() {
        guard Self.motionAllowed else { return }
        let card = DiffCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        Self.configure(card, isPreview: true)
        #expect(card.leavingWords.isEmpty)
        Self.configure(card, isPreview: false)
        #expect(card.layer?.animation(forKey: kCATransition) == nil)
        #expect(card.leavingWords.count == 2)
        #expect(card.headerText.layer?.mask != nil)
        // They part right after the path, not where the counts end.
        let split = (card.leavingWords.first?.frame.maxX ?? 0) - card.headerText.frame.minX
        #expect(split > 0 && split < ToolRowHeader.usedWidth(of: card.headerText) - 8)

        // The call's time comes in an update of its own: it fades in, and the words go on leaving.
        Self.configure(card, isPreview: false, elapsed: 0.2)
        #expect(card.elapsedLabel.layer?.animation(forKey: "pcode.row.part") != nil)
        #expect(card.leavingWords.count == 2)

        card.resetForTranscriptReuse()
        #expect(card.leavingWords.isEmpty)
        #expect(card.headerText.layer?.mask == nil)
    }

    /// A path too long for the row is cut in the middle, elsewhere for each ending, so none of
    /// the old line stays under the new one.
    @Test func anAppliedEditWithACutPathSwapsItsWholeLine() throws {
        guard Self.motionAllowed else { return }
        let card = DiffCardView(frame: CGRect(x: 0, y: 0, width: 600, height: 24))
        let window = Self.window(card)
        defer { window.contentView = nil }
        let path = "Sources/" + String(repeating: "deeply/nested/folder/", count: 8) + "a.swift"
        Self.configure(card, path: path, isPreview: true)
        Self.configure(card, path: path, isPreview: false)
        #expect(card.leavingWords.count == 1)
        let fade = try #require(card.leavingWords.first?.animation(forKey: "pcode.row.words"))
        #expect(abs(fade.duration - Motion.scaled(Motion.wordsLeaveDuration)) < 0.001)
    }

    @Test func aRenamedRowKeepsItsTurn() {
        var queue = RevealQueue()
        for id in ["preview", "next"] { queue.enqueue(itemID: id, style: .curtain, targetExtent: 24, progress: 3) }
        queue.rename("preview", to: "call")
        #expect(queue.entries.map(\.itemID) == ["call", "next"])
        #expect(queue.entries.first?.progress == 3)
    }

    /// Otherwise the row above, still sliding up, would be drawn over the new one.
    @Test func aCallThatStartsDuringAFoldJoinsItsSlide() throws {
        let view = TranscriptScrollView(typography: .shared, theme: Self.theme)
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = Self.window(view)
        defer { window.contentView = nil }
        let doc = view.transcriptDocumentView
        doc.setPaneActive(true)
        let reducer = TranscriptEventReducer(documentView: doc)
        func start(_ id: String) {
            reducer.apply(
                .toolStarted(callID: id, parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""),
                reveal: true)
        }
        func row(_ id: String) throws -> CALayer { try #require(doc.mountedRow(forItemID: "call-\(id)")?.layer) }
        reducer.apply(.turnStarted(prompt: "Look", isSide: false, runID: "r1"), reveal: false)
        start("a")
        #expect(try row("a").animation(forKey: CALayer.rowShiftKey) == nil)
        try row("a").glideRow(from: 24, limit: 400, .liveFold)
        start("b")
        let above = try #require(try row("a").animation(forKey: CALayer.rowShiftKey))
        let below = try #require(try row("b").animation(forKey: CALayer.rowShiftKey))
        #expect(below.beginTime == above.beginTime)
    }

    /// The first fold swaps the heading's own row for a group. The guide under it is the same
    /// line to the reader, so it must not blink out and in.
    @Test func aGuideCarriesOnWhenItsParentRowIsReplaced() throws {
        let layer = NestingGuideLayer()
        func guide(_ id: String, hookY: CGFloat) -> NestingGuides.Guide {
            .init(id: id, x: 20, top: 50, hookY: hookY, hookMaxX: 27)
        }
        let color = CGColor(gray: 1, alpha: 0.2)
        layer.show([guide("1/live-heading", hookY: 110)], color: color, scale: 2)
        let before = layer.drawn
        layer.show([guide("1/group", hookY: 86)], color: color, scale: 2)
        layer.glide(from: before, shift: 0, limit: 400, .liveFold)
        let line = try #require(layer.lines["1/group"])
        #expect(line.animation(forKey: NestingGuideLayer.glideKey) != nil)
        #expect(line.animation(forKey: "pcode.guide.fade") == nil)
        #expect(layer.sublayers?.count == 1)

        // With no rows left it fades instead of vanishing.
        let last = layer.drawn
        layer.show([], color: color, scale: 2)
        layer.glide(from: last, shift: 0, limit: 400, .liveFold)
        #expect(layer.sublayers?.count == 1)
        #expect(layer.sublayers?.first?.animation(forKey: "pcode.guide.fade") != nil)
    }

    /// A row that folds by itself is well on its way out before the gap it leaves starts to close.
    @Test func aLiveFoldFadesBeforeItCloses() {
        let fold = Motion.Glide.liveFold
        var points: [[Float]] = (1...2).map { index in
            var point: [Float] = [0, 0]
            fold.timing.getControlPoint(at: index, values: &point)
            return point
        }
        points.insert([0, 0], at: 0)
        points.append([1, 1])
        func at(_ t: Float, _ axis: Int) -> Float {
            let u = 1 - t
            return 3 * u * u * t * points[1][axis] + 3 * u * t * t * points[2][axis] + t * t * t
        }
        let halfFaded = Float(fold.fadeDuration * 0.5 / fold.duration)
        var t: Float = 0
        while at(t, 0) < halfFaded { t += 0.001 }
        #expect(at(t, 1) < 0.1)
    }
}
