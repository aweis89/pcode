import AppKit
import Foundation
import Testing
@testable import Pcode

/// Where the transcript is scrolled to, and everything it tells its owner, through scripted
/// sessions. Each scenario's record is compared, line by line, with `ScrollScenarios/<name>.txt`.
///
/// These say what the transcript does, not what it should: a change that moves a line on
/// purpose replaces the file with the one the failure names, and the diff is what to review.
///
/// Time comes in fixed steps and nothing waits on the run loop. The display link never fires
/// here because a test never lets the run loop turn. The positions are those of this
/// machine's fonts: after a macOS update that changes them, record the files again from a
/// commit known to be good.
@Suite(.serialized)
struct ScrollScenarioTests {
    typealias Item = TranscriptItem

    // MARK: The recorder

    /// Row heights round to the backing scale, which otherwise depends on the display.
    private final class RetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    @MainActor private final class Recorder {
        let window: NSWindow
        let scrollView: TranscriptScrollView
        var doc: TranscriptDocumentView { scrollView.transcriptDocumentView }
        var clip: NSClipView { scrollView.contentView }
        private(set) var lines: [String] = []
        private(set) var hash: UInt64 = 14_695_981_039_346_656_037
        /// What happened since the last line, in order: scrolls, resizes and callbacks.
        private var events: [String] = []
        private var observers: [NSObjectProtocol] = []
        private var now: TimeInterval = 1000
        /// Random walks write short lines and hash the full ones.
        var isBrief = false

        init(width: CGFloat = 640, height: CGFloat = 420, holds: Bool = true) {
            let theme = TranscriptTheme.make(background: .white, foreground: .black)
            let typography = TypographySnapshot(
                style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false, codeFamily: "Menlo")
            scrollView = TranscriptScrollView(
                typography: .shared, theme: theme, typographyTransform: { _ in typography })
            scrollView.frame = CGRect(x: 0, y: 0, width: width, height: height)
            scrollView.scrollerStyle = .overlay
            let doc = scrollView.transcriptDocumentView
            doc.groupTools = false
            doc.demoteNotes = false
            doc.foldsFinishedWork = false
            doc.foldsSections = false
            doc.autoExpand = []
            doc.promptStyle = .leftWash
            doc.setShowThinking(true, animate: false)
            doc.following.holdsAtAnswers = holds
            doc.reveals.paceMode = .typed
            doc.reveals.look = .init()
            doc.liveTurn.minimumDraftInterval = 0
            doc.cardHolds.minimumLiveCardSeconds = 0
            doc.cardHolds.minimumRunningLookSeconds = 0
            doc.minimumTickerSeconds = 0
            doc.offscreenMeasureRadius = 0
            // Finished by hand, never by its timer.
            doc.following.dwellDuration = 1000
            window = RetinaWindow(
                contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let content = NSView(frame: scrollView.frame)
            window.contentView = content
            content.addSubview(scrollView)
            scrollView.layoutSubtreeIfNeeded()
            doc.following.clock = { [weak self] in self?.now ?? 0 }
            observe()
        }

        func close() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            window.contentView = nil
        }

        /// Weakly: a transcript can outlive its test, and it still answers a change of the
        /// settings that a later test makes.
        private func observe() {
            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.event("y" + Self.text(self.clip.bounds.origin.y))
                }
            })
            doc.postsFrameChangedNotifications = true
            observers.append(center.addObserver(
                forName: NSView.frameDidChangeNotification, object: doc, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.event("h" + Self.text(self.doc.frame.height))
                }
            })
            let showsPill = doc.onJumpToBottomVisibilityChanged
            doc.onJumpToBottomVisibilityChanged = { [weak self] visible in
                self?.event(visible ? "pill+" : "pill-")
                showsPill?(visible)
            }
            let showsGlide = doc.onSmoothGlideActiveChanged
            doc.onSmoothGlideActiveChanged = { [weak self] active in
                self?.event(active ? "glide+" : "glide-")
                showsGlide?(active)
            }
            let showsReturn = doc.onReturnToPreviousVisibilityChanged
            doc.onReturnToPreviousVisibilityChanged = { [weak self] visible in
                self?.event(visible ? "return+" : "return-")
                showsReturn?(visible)
            }
            doc.onVisibleTurnChanged = { [weak self] in self?.event("turn:\($0 ?? "nil")") }
            doc.onContentHeightChange = { [weak self] in self?.event("c" + Self.text($0)) }
        }

        private func event(_ text: String) {
            if events.last != text { events.append(text) }
        }

        static func text(_ value: CGFloat) -> String {
            let rounded = (value * 100).rounded() / 100
            return rounded == rounded.rounded() ? "\(Int(rounded))" : "\(Double(rounded))"
        }

        private static func hashed(_ text: String, onto hash: UInt64 = 14_695_981_039_346_656_037) -> UInt64 {
            text.utf8.reduce(hash) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        }

        /// A glide's frames as its first and last, how many there were, and a hash of them all.
        private static func shortened(_ events: [String]) -> [String] {
            var result: [String] = []
            for run in events.split(whereSeparator: { !$0.hasPrefix("y") }).filter({ $0.count > 6 }).reversed() {
                if result.isEmpty { result = events }
                let hash = String(hashed(run.joined(separator: " ")), radix: 16)
                result.replaceSubrange(
                    run.indices, with: ["\(run.first!)...\(run.last!)(\(run.count) #\(hash.suffix(6)))"])
            }
            return result.isEmpty ? events : result
        }

        /// Record the state after `body`.
        func step(_ name: String, _ body: () -> Void = {}) {
            body()
            now += 0.2
            let origin = clip.bounds.origin.y
            let mode: String
            switch doc.following.mode {
            case .pinnedToBottom: mode = "pinned"
            case .pausedAway: mode = "paused"
            case .resumingDwell: mode = "dwell"
            case .userScrolledUp: mode = "up"
            }
            var state = "y=\(Self.text(origin)) h=\(Self.text(doc.frame.height))"
                + " c=\(Self.text(doc.layoutEngine.totalHeight)) slack=\(Self.text(doc.following.bottomSlack)) \(mode)"
            if doc.following.isLiveScrolling { state += " live" }
            if doc.following.isResuming { state += " resuming" } else if doc.following.glidesWithGrowth { state += " gliding" }
            if doc.following.hasUnread { state += " unread" }
            if doc.isDisplayLinkRunningForTesting { state += " link" }
            state += " turn=\(doc.currentVisibleTurnID() ?? "nil")/\(doc.places.shownTurnID ?? "nil")"
            if let heading = doc.liveHeadingID { state += " live=\(heading)" }
            if doc.resultFooterHeight > 0, let footer = doc.resultFooterView {
                state += " footer=\(Self.text(footer.frame.minY - origin))"
            }
            let bottom = clip.bounds.height
            let rows = doc.items.indices.compactMap { index -> String? in
                let entry = doc.layoutEngine.entries[index]
                let top = entry.yOffset - origin
                guard top < bottom, top + entry.height > 0 else { return nil }
                let id = doc.items[index].id
                let shown = doc.mountedRow(forItemID: id)
                var text = "\(id)@\(Self.text(top))+\(Self.text(entry.height))"
                if let shown, abs(shown.frame.minY - entry.yOffset) > 0.01 || abs(shown.frame.height - entry.height) > 0.01 {
                    text += "!\(Self.text(shown.frame.minY - origin))+\(Self.text(shown.frame.height))"
                }
                if shown == nil { text += "?" }
                if doc.shrinkHolds.isHolding(id) { text += "*" }
                return text
            }
            let detail = " | \(rows.joined(separator: " ")) | \(Self.shortened(events).joined(separator: " "))"
            events = []
            hash = Self.hashed(state + detail, onto: hash)
            lines.append("\(name): \(state)" + (isBrief ? " #\(String(hash, radix: 16))" : detail))
        }

        // MARK: What a session does

        func frames(_ count: Int, _ label: String = "frames") {
            step("\(label) \(count)") {
                for _ in 0..<count {
                    now += 1.0 / 60
                    doc.stepDisplayLinkForTesting(dt: 1.0 / 60)
                }
            }
        }

        func layout() { scrollView.layoutSubtreeIfNeeded() }

        /// The reader dragging a trackpad: every move is its own notification.
        func scroll(by deltas: [CGFloat], lifts: Bool = true) {
            doc.handleWillStartLiveScroll()
            for delta in deltas { move(by: delta) }
            if lifts { doc.handleDidEndLiveScroll() }
        }

        /// A wheel or scroller with no live scroll around it.
        func move(by delta: CGFloat) {
            let highest = max(0, doc.frame.height + scrollView.contentInsets.bottom - clip.bounds.height)
            clip.scroll(to: CGPoint(x: 0, y: min(max(0, clip.bounds.origin.y + delta), highest)))
            scrollView.reflectScrolledClipView(clip)
        }

        func resize(width: CGFloat? = nil, height: CGFloat? = nil) {
            var frame = scrollView.frame
            if let width { frame.size.width = width }
            if let height { frame.size.height = height }
            scrollView.frame = frame
            layout()
        }

        func ask(_ number: Int, pinning: Bool = true) {
            doc.beginStreamingTurn(prompt: "Question \(number)?", turnID: "t\(number)", forcePin: pinning)
        }

        func say(_ range: Range<Int>, _ words: Int = 14) {
            for index in range { doc.appendStreamingDelta(ScrollScenarioTests.paragraph(index, words) + "\n\n") }
        }

        func run(_ id: String, running: Bool = false, lines: Int = 0, open: Bool = false) {
            doc.upsertItem(ScrollScenarioTests.tool(id, running: running, lines: lines, open: open), reveal: true)
        }

        /// Where Back would return to, as an event of the next line.
        func notePositions() {
            func text(_ position: TranscriptPosition?) -> String {
                switch position {
                case .bottom: return "bottom"
                case .turn(let id, let offset): return "\(id)+\(Self.text(offset))"
                case .match: return "match"
                case nil: return "nil"
                }
            }
            event("at:\(text(doc.navigationPosition()))/\(text(doc.navigationPosition(snapshotBottom: true)))")
        }

        func compare(with name: String) {
            let recorded = lines.joined(separator: "\n") + "\n"
            let url = Bundle(for: Recorder.self).url(forResource: name, withExtension: "txt")
            let expected = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            guard recorded != expected else { return }
            let actual = URL(fileURLWithPath: "/tmp/pcode-scroll-scenarios/\(name).txt")
            try? FileManager.default.createDirectory(
                at: actual.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? recorded.write(to: actual, atomically: true, encoding: .utf8)
            let old = expected.split(separator: "\n"), new = recorded.split(separator: "\n")
            let first = zip(old, new).enumerated().first { $1.0 != $1.1 }
            Issue.record("""
                \(name) moved at line \((first?.offset ?? min(old.count, new.count)) + 1) (recorded in \(actual.path))
                was: \(first.map { String($1.0) } ?? "\(old.count) lines")
                now: \(first.map { String($1.1) } ?? "\(new.count) lines")
                """)
        }
    }

    // MARK: Rows

    private static func paragraph(_ index: Int, _ words: Int = 14) -> String {
        let vocabulary = ["the", "build", "reads", "every", "source", "file", "once", "and", "keeps", "its", "result"]
        return "Paragraph \(index)" + (0..<words).map { " " + vocabulary[($0 * 7 + index) % vocabulary.count] }.joined() + "."
    }

    private static func row(_ id: String, _ payload: Item.Payload, spacing: CGFloat = 8, turnID: String? = nil) -> Item {
        Item(id: id, payload: payload, spacingAfter: spacing, turnID: turnID)
    }

    private static func prose(_ id: String, _ text: String) -> Item {
        row(id, .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil))
    }

    private static func tool(_ id: String, running: Bool = false, lines: Int = 0, open: Bool = false) -> Item {
        row(id, .tool(PeekToolCall(
            id: 1, name: "shell", detail: "make \(id)", failed: false, elapsedSeconds: running ? nil : 1,
            command: "make \(id)", output: (0..<lines).map { "output \($0)" }.joined(separator: "\n"),
            isRunning: running, startedAt: nil), isExpanded: open))
    }

    private static func thinking(_ id: String, _ words: Int) -> Item {
        row(id, .thinking(ThinkingPayload(text: paragraph(3, words), isStreaming: false, elapsedSeconds: 2)))
    }

    /// `turns` finished turns: a prompt, a thought, a note, two commands and an answer each.
    private static func history(_ turns: Int, from first: Int = 1, answer: Int = 3) -> [Item] {
        (first..<first + turns).flatMap { turn -> [Item] in
            [row("p\(turn)", .prompt(label: "", text: "Earlier question \(turn)", isSide: false), spacing: 12, turnID: "t\(turn)"),
             thinking("h\(turn)", 30),
             prose("n\(turn)-b0", "Looking into it now."),
             tool("a\(turn)"), tool("b\(turn)")]
                + (0..<answer).map { prose("m\(turn)-b\($0)", paragraph(turn * 10 + $0, 24)) }
        }
    }

    // MARK: Scenarios

    static let scenarios = [
        "stream-pinned", "stream-scrolled-up", "folds-around", "folds-pinned", "shrink-pinned", "shrink-mid-glide",
        "answer-hold", "answer-hold-released", "result-footer", "live-heading", "pane-resume", "pane-resume-finished",
        "resize", "insets", "toggles", "reload", "jumps", "divider", "search", "peek", "measuring", "detached",
        "reader-toggles", "wheel",
    ]

    @Test(arguments: scenarios) @MainActor func scrollsAsRecorded(_ name: String) {
        let recorder = Recorder()
        defer { recorder.close() }
        Self.play(name, recorder)
        recorder.compare(with: name)
    }

    /// Long made-up sessions, for the combinations nobody thought of.
    @Test(arguments: 1...6) @MainActor func wandersAsRecorded(seed: Int) {
        let recorder = Recorder(holds: seed % 3 != 0)
        defer { recorder.close() }
        recorder.isBrief = true
        Self.wander(seed: UInt64(seed), recorder)
        recorder.compare(with: "wander-\(seed)")
    }

    /// The plan drawer hangs over the top of the transcript.
    @Test @MainActor func theTopInsetMovesOnlyATranscriptTooShortForIt() {
        let r = Recorder()
        defer { r.close() }
        let doc = r.doc
        func origin() -> CGFloat { r.clip.bounds.minY }

        // Short: its first line starts below the drawer, and goes back when that closes.
        doc.setItems(Array(Self.history(1).prefix(1)), pinToBottom: true)
        r.layout()
        #expect(origin() == 0)
        r.scrollView.topContentInset = 150
        r.layout()
        #expect(origin() == -150)
        r.scrollView.topContentInset = 0
        r.layout()
        #expect(origin() == 0)

        // Filling the pane: nothing on screen moves, following the end...
        doc.setItems(Self.history(6), pinToBottom: true)
        r.layout()
        let end = origin()
        #expect(end > 150)
        r.scrollView.topContentInset = 150
        r.layout()
        #expect(origin() == end)
        r.scrollView.topContentInset = 0
        r.layout()
        #expect(origin() == end)

        // ...or scrolled up.
        r.scroll(by: [-120])
        let up = origin()
        r.scrollView.topContentInset = 150
        r.layout()
        #expect(origin() == up)

        // The first lines can be scrolled clear of it, and closing it leaves no gap above them.
        r.clip.scroll(to: CGPoint(x: 0, y: -150))
        r.scrollView.reflectScrolledClipView(r.clip)
        #expect(origin() == -150)
        r.scrollView.topContentInset = 0
        r.layout()
        #expect(origin() == 0)
    }

    /// The plan drawer steps aside for the find bar, which takes the same spot.
    @Test @MainActor func reportsTheFindBarComingAndGoing() {
        let r = Recorder()
        defer { r.close() }
        r.doc.setItems(Self.history(3), pinToBottom: true)
        var reported: [Bool] = []
        r.scrollView.onFindBarChange = { reported.append($0) }
        r.scrollView.textFinder.performAction(.showFindInterface)
        #expect(reported.last == true)
        r.scrollView.textFinder.performAction(.hideFindInterface)
        #expect(reported.last == false)
    }

    /// The drawer grows with the plan while an answer streams: the glide goes on as it was.
    @Test @MainActor func theTopInsetLeavesAGlideAlone() {
        let r = Recorder(holds: false)
        defer { r.close() }
        let doc = r.doc
        doc.setItems(Self.history(4), pinToBottom: true)
        r.ask(5)
        doc.beginStreamingMessage(id: "m")
        r.say(0..<6)
        r.frames(2)
        func toGo() -> CGFloat { doc.frame.height - r.clip.bounds.maxY }
        #expect(toGo() > 1)
        for inset in [CGFloat(100), 160, 0] {
            let before = r.clip.bounds.minY
            r.scrollView.topContentInset = inset
            r.layout()
            #expect(r.clip.bounds.minY == before)
        }
        r.frames(600)
        #expect(abs(toGo()) < 1)
    }

    /// Opened over an answer still streaming, the drawer neither pulls the answer down nor
    /// lets it stream off the top unread.
    @Test @MainActor func anAnswerUnderTheTopInsetStillHoldsAtTheTop() throws {
        let r = Recorder()
        defer { r.close() }
        let doc = r.doc
        doc.setItems(Self.history(4), pinToBottom: true)
        r.ask(5)
        doc.beginStreamingMessage(id: "m")
        func top() throws -> CGFloat {
            let start = try #require(Narration.latestAnswerStart(in: doc.items))
            return doc.layoutEngine.entries[start.index].yOffset - r.clip.bounds.minY
        }
        r.say(0..<1)
        var said = 1
        while try top() > 120, said < 60 {
            r.say(said..<said + 1)
            r.frames(120)
            said += 1
        }
        #expect(doc.following.mode == .pinnedToBottom)
        let before = r.clip.bounds.minY
        r.scrollView.topContentInset = 200
        r.layout()
        #expect(r.clip.bounds.minY == before)
        r.say(said..<said + 30)
        r.frames(1200)
        #expect(doc.following.mode == .userScrolledUp)
        #expect(abs(try top() - ScrollFollowing.answerTopMargin) < 1)
    }

    /// A search match or a revealed tool row lands where the drawer doesn't cover it.
    @Test @MainActor func jumpsLandBelowTheTopInset() throws {
        let r = Recorder()
        defer { r.close() }
        r.doc.setItems(Self.history(6), pinToBottom: true)
        r.scrollView.topContentInset = 200
        r.layout()
        for id in ["a2", "m3-b0"] {
            let index = try #require(r.doc.items.firstIndex { $0.id == id })
            r.doc.scrollItemToVisible(at: index)
            let top = r.doc.layoutEngine.entries[index].yOffset - r.clip.bounds.minY
            #expect(top >= 200 && top < r.clip.bounds.height, "\(id) at \(top)")
        }
    }

    /// Leaving again during the pause ends it: its timer, still to fire, must not cut short the
    /// pause of the next return.
    @Test @MainActor func aPauseOutlivesTheTimerOfTheOneBefore() async throws {
        let r = Recorder()
        defer { r.close() }
        let doc = r.doc
        doc.setItems(Self.history(3), pinToBottom: true)
        r.ask(4)
        func leaveAndReturn(pausing duration: TimeInterval) {
            doc.setPaneActive(false)
            r.run("c\(duration)", lines: 12, open: true)
            doc.following.dwellDuration = duration
            doc.setPaneActive(true)
        }
        leaveAndReturn(pausing: 0.1)
        #expect(doc.following.mode == .resumingDwell)
        leaveAndReturn(pausing: 1000)
        try await Task.sleep(for: .seconds(0.4))
        #expect(doc.following.mode == .resumingDwell)
        leaveAndReturn(pausing: 0.1)
        for _ in 0..<100 where doc.following.mode == .resumingDwell { try await Task.sleep(for: .seconds(0.05)) }
        #expect(doc.following.mode == .pinnedToBottom)
    }

    @MainActor private static func play(_ name: String, _ r: Recorder) {
        let doc = r.doc
        switch name {
        case "stream-pinned":
            r.step("empty")
            r.step("ask") { r.ask(1) }
            r.step("first words") { r.doc.beginStreamingMessage(id: "m"); doc.appendStreamingDelta("Looking at") }
            r.frames(4)
            for index in 0..<4 {
                r.step("say \(index)") { r.say(index..<index + 1, 30) }
                r.frames(5)
            }
            r.step("run") { doc.finishStreamingMessage(); r.run("a", running: true) }
            r.frames(10)
            r.step("ran") { r.run("a", lines: 4) }
            for index in 0..<8 { r.step("run \(index)") { r.run("c\(index)") }; r.frames(6) }
            r.step("two commands") { r.run("d1", running: true); r.run("d2", running: true, lines: 8, open: true) }
            r.frames(20)
            r.step("answer") { doc.beginStreamingMessage(id: "answer"); r.say(0..<2) }
            r.frames(20)
            r.step("fence") { doc.appendStreamingDelta("```swift\nlet a = 1\nlet b = 2\nlet c = 3\n```\n\nDone.") }
            r.frames(200)
            r.step("end") { doc.finishStreamingTurn(status: .complete) }
            r.frames(200)
            r.step("next") { r.ask(2) }
            r.frames(200)

        case "stream-scrolled-up":
            r.step("history") { doc.setItems(history(5), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(6) }
            r.step("say") { doc.beginStreamingMessage(id: "m"); r.say(0..<3) }
            r.frames(20)
            r.step("scroll up") { r.scroll(by: [-20, -60, -120]) }
            for index in 3..<8 { r.step("say \(index)") { r.say(index..<index + 1, 30) }; r.frames(4) }
            r.step("run") { doc.finishStreamingMessage(); r.run("a", running: true) }
            r.step("ran") { r.run("a", lines: 6) }
            r.step("scrolling") { r.scroll(by: [-30, -30], lifts: false) }
            r.step("say while scrolling") { doc.beginStreamingMessage(id: "n"); r.say(8..<10) }
            r.step("lifts") { doc.handleDidEndLiveScroll() }
            r.step("nearly down") { r.scroll(by: [200]) }
            r.step("down") { r.scroll(by: [4000]) }
            r.step("say") { r.say(10..<12) }
            r.frames(30)
            r.step("new prompt while up") { r.scroll(by: [-300]); r.ask(7, pinning: false) }
            r.step("own prompt while up") { r.ask(8) }
            r.frames(120)
            r.step("end") { doc.finishStreamingTurn(status: .cancelled) }

        case "folds-around":
            doc.groupTools = true
            doc.foldsSections = true
            for (label, offset) in [("above", CGFloat(260)), ("inside", 620), ("below", 1500)] {
                r.step("history \(label)") { doc.setItems(history(4, answer: 4), pinToBottom: true); r.layout() }
                r.step("ask") { r.ask(5) }
                for index in 0..<3 { r.step("run \(index)") { r.run("c\(index)") } }
                r.step("note") { doc.beginStreamingMessage(id: "n"); r.say(0..<3); doc.finishStreamingMessage() }
                r.step("scroll up") { r.scroll(by: [-offset]) }
                r.step("open a group") {
                    if let group = doc.items.first(where: { $0.kind == .toolGroup }) {
                        doc.toggleExpansionForAccessibility(id: group.id)
                    }
                }
                for index in 3..<7 {
                    r.step("run \(index)") { r.run("c\(index)", running: true) }
                    r.step("ran \(index)") { r.run("c\(index)", lines: index) }
                }
                r.step("answer") { doc.beginStreamingMessage(id: "answer"); r.say(3..<6) }
                r.step("fold all") { doc.foldsFinishedWork = true }
                r.step("end") { doc.finishStreamingTurn(status: .complete) }
                r.step("unfold all") { doc.foldsFinishedWork = false }
            }

        case "folds-pinned":
            doc.groupTools = true
            doc.demoteNotes = true
            doc.foldsFinishedWork = true
            doc.foldsSections = true
            r.step("history") { doc.setItems(history(3), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(4) }
            for round in 0..<3 {
                r.step("note \(round)") { doc.beginStreamingMessage(id: "n\(round)"); r.say(round..<round + 2, 20) }
                r.frames(8)
                r.step("run \(round)") {
                    doc.finishStreamingMessage()
                    r.run("c\(round)", running: true); r.run("d\(round)", running: true)
                }
                r.frames(8)
                r.step("ran \(round)") { r.run("c\(round)"); r.run("d\(round)", lines: 3) }
                r.frames(8)
            }
            r.step("answer") { doc.beginStreamingMessage(id: "answer"); r.say(0..<4) }
            r.frames(40)
            r.step("end") { doc.finishStreamingTurn(status: .complete) }
            r.frames(200)

        case "shrink-pinned":
            r.step("history") { doc.setItems(history(3), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(4) }
            r.step("open command") { r.run("a", running: true, lines: 10, open: true) }
            r.frames(200)
            r.step("shorter") { r.run("a", running: true, lines: 5, open: true) }
            r.step("shorter still") { r.run("a", lines: 1, open: true) }
            r.step("grows into the gap") { r.run("b") }
            r.step("another open") { r.run("c", running: true, lines: 9, open: true) }
            r.frames(200)
            r.step("answer") { doc.beginStreamingMessage(id: "answer"); r.say(0..<2) }
            r.frames(200)
            r.step("shrinks over the answer") { r.run("c", lines: 1, open: true) }
            r.step("say on") { r.say(2..<6) }
            r.frames(300)
            r.step("say on") { r.say(6..<14, 30) }
            r.frames(300)
            r.step("remove last") { if let last = doc.items.last { doc.removeItem(id: last.id) } }
            r.step("scroll up from slack") { r.scroll(by: [-40]) }
            r.step("down again") { r.scroll(by: [400]) }
            r.step("end") { doc.finishStreamingTurn(status: .failed) }

        case "shrink-mid-glide":
            r.step("history") { doc.setItems(history(3), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(4) }
            r.step("open command") { r.run("a", running: true, lines: 12, open: true) }
            r.frames(12)
            r.step("shrinks") { r.run("a", lines: 2, open: true) }
            r.frames(6)
            r.step("more") { for index in 0..<6 { r.run("c\(index)") } }
            r.frames(6)
            r.step("group") { doc.groupTools = true }
            r.frames(6)
            r.step("run") { r.run("z", running: true, lines: 12, open: true) }
            r.frames(4)
            r.step("wheel down mid-glide") { r.move(by: 12) }
            r.frames(2)
            r.step("wheel up mid-glide") { r.move(by: -30) }
            r.frames(4)

        case "answer-hold":
            r.step("history") { doc.setItems(history(2), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(3) }
            r.step("answer") { doc.beginStreamingMessage(id: "answer") }
            for index in 0..<14 { r.step("say \(index)") { r.say(index..<index + 1, 30) }; r.frames(12) }
            r.step("reads on") { r.scroll(by: [60, 60]) }
            r.step("say") { r.say(14..<16) }
            r.step("reaches the end") { r.scroll(by: [4000]) }
            r.step("say") { r.say(16..<20) }
            r.frames(200)
            r.step("end") { doc.finishStreamingTurn(status: .complete) }
            r.step("history redrawn") { doc.setItems(doc.rawItems, pinToBottom: true) }

        case "answer-hold-released":
            r.step("ask") { r.ask(1) }
            r.step("answer in one go") { doc.beginStreamingMessage(id: "m"); r.say(0..<16, 30) }
            r.frames(30)
            r.step("works on") { doc.finishStreamingMessage(); r.run("a", running: true) }
            r.frames(30)
            r.step("ran") { r.run("a") }
            r.frames(300)
            r.step("second answer") { doc.beginStreamingMessage(id: "n"); r.say(20..<36, 30) }
            r.frames(200)
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("works on") { doc.finishStreamingMessage(); r.run("b", running: true) }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("dwell over") { doc.completeResumingDwellIfNeeded() }
            r.frames(60)
            r.step("third answer") { doc.beginStreamingMessage(id: "o"); r.say(40..<56, 30) }
            r.frames(300)
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("say") { r.say(56..<58) }
            r.frames(100)

        case "result-footer":
            r.step("history") { doc.setItems(history(4), pinToBottom: true); r.layout() }
            r.step("install") { doc.installResultFooter(NSView()) }
            r.step("small") { doc.setResultFooterHeight(80) }
            r.step("taller") { doc.setResultFooterHeight(160) }
            r.step("shorter") { doc.setResultFooterHeight(60) }
            r.step("gone") { doc.setResultFooterHeight(0) }
            r.step("too tall") { doc.setResultFooterHeight(700) }
            r.step("taller while held") { doc.setResultFooterHeight(800) }
            r.step("jump to its end") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("gone") { doc.setResultFooterHeight(0) }
            r.step("scroll up") { r.scroll(by: [-200]) }
            r.step("lands out of view") { doc.setResultFooterHeight(500) }
            r.step("down") { r.scroll(by: [5000]) }
            r.step("removed") { doc.removeResultFooter() }
            r.step("turn over") { r.ask(5); doc.beginStreamingMessage(id: "answer"); r.say(0..<12, 30) }
            r.step("installed") { doc.installResultFooter(NSView()); doc.setResultFooterHeight(120) }
            r.step("end") { doc.finishStreamingTurn(status: .complete) }

        case "live-heading":
            r.step("history") { doc.setItems(history(3), pinToBottom: true); r.layout() }
            r.step("footer") { doc.installResultFooter(NSView()); doc.setResultFooterHeight(300) }
            r.step("live") { r.ask(4); doc.setTurnLive(true) { _ in NSView() } }
            r.frames(4)
            r.step("open command") { r.run("a", running: true, lines: 10, open: true) }
            r.frames(10)
            r.step("shrinks") { r.run("a", lines: 1, open: true) }
            r.frames(100)
            r.step("shrinks at rest") { r.run("b", running: true, lines: 8, open: true) }
            r.frames(200)
            r.step("settles") { r.run("b", lines: 2, open: true) }
            r.step("wheel up") { r.move(by: -60) }
            r.step("further") { r.move(by: -200) }
            r.step("say") { doc.beginStreamingMessage(id: "answer"); r.say(0..<4) }
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("say") { r.say(4..<8) }
            r.step("returns") { doc.setPaneActive(true); doc.completeResumingDwellIfNeeded() }
            r.frames(100)
            r.step("end") { doc.finishStreamingTurn(status: .complete); doc.setTurnLive(false) { _ in NSView() } }

        case "pane-resume":
            r.step("history") { doc.setItems(history(3), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(4) }
            r.step("runs") { for index in 0..<4 { r.run("a\(index)") } }
            r.frames(6)
            r.step("leaves mid-glide") { doc.setPaneActive(false) }
            for index in 0..<6 { r.step("run \(index)") { r.run("c\(index)", lines: 6, open: true) } }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("run while dwelling") { r.run("d", running: true, lines: 5, open: true) }
            r.step("dwell over") { doc.completeResumingDwellIfNeeded() }
            for _ in 0..<5 { r.frames(8) }
            r.step("say") { doc.beginStreamingMessage(id: "n"); r.say(0..<2) }
            r.frames(300)
            r.step("leaves at rest") { doc.setPaneActive(false) }
            r.step("returns, nothing new") { doc.setPaneActive(true) }
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("shrinks away") { r.run("d", lines: 1, open: true) }
            r.step("grows a little") { doc.finishStreamingMessage(); r.run("e") }
            r.step("reader wheels") { r.move(by: -100) }
            r.step("forced pause") { doc.setPaneActive(false, forcePause: true) }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("leaves again") { doc.setPaneActive(false) }
            r.step("run") { for index in 6..<12 { r.run("c\(index)", lines: 6, open: true) } }
            r.step("jump while away") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("run") { r.run("f", lines: 6, open: true) }
            r.step("window hidden") { doc.setPaneActive(false, forcePause: true) }
            r.step("run") { r.run("g", lines: 9, open: true) }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("reader scrolls during dwell") { r.scroll(by: [-30]) }

        case "pane-resume-finished":
            r.step("history") { doc.setItems(history(3), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(4) }
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("short answer") { doc.beginStreamingMessage(id: "m"); r.say(0..<4, 30) }
            r.step("end") { doc.finishStreamingTurn(status: .complete) }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("next") { r.ask(5) }
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("long answer") { doc.beginStreamingMessage(id: "n"); r.say(0..<20, 30) }
            r.step("end") { doc.finishStreamingTurn(status: .complete) }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("next") { r.ask(6) }
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("runs") { for index in 0..<8 { r.run("c\(index)", lines: 5, open: true) } }
            r.step("returns") { doc.setPaneActive(true) }
            r.step("ends while dwelling") { doc.finishStreamingTurn(status: .complete) }
            r.step("dwell over") { doc.completeResumingDwellIfNeeded() }
            r.step("leaves") { doc.setPaneActive(false) }
            r.step("window grows") { r.resize(height: 520) }
            r.step("returns") { doc.setPaneActive(true) }

        case "resize":
            r.step("history") { doc.setItems(history(5), pinToBottom: true); r.layout() }
            func resizes(_ label: String) {
                r.step("\(label) narrower") { r.resize(width: 480) }
                r.step("\(label) settled") { doc.finishWidthSettling() }
                r.step("\(label) wider") { r.resize(width: 900) }
                r.step("\(label) wider again") { r.resize(width: 700) }
                r.step("\(label) settled") { doc.finishWidthSettling() }
                r.step("\(label) shorter") { r.resize(height: 260) }
                r.step("\(label) taller") { r.resize(height: 600) }
                r.step("\(label) both") { r.resize(width: 640, height: 420); doc.finishWidthSettling() }
            }
            resizes("pinned")
            r.step("scroll up") { r.scroll(by: [-500]) }
            resizes("up")
            r.step("all of it fits") { r.resize(height: 9000) }
            r.step("back") { r.resize(height: 420) }
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("ask") { r.ask(6) }
            r.step("open command") { r.run("a", running: true, lines: 10, open: true) }
            r.frames(6)
            resizes("streaming")
            r.step("shrinks") { r.run("a", lines: 1, open: true) }
            r.step("leaves") { doc.setPaneActive(false) }
            resizes("paused")

        case "insets":
            r.step("history") { doc.setItems(history(4), pinToBottom: true); r.layout() }
            r.step("dock") { r.scrollView.bottomContentInset = 120; r.layout() }
            r.step("dock and steering") { r.scrollView.extraBottomScrollPadding = 60; r.layout() }
            r.step("ask") { r.ask(5) }
            r.step("say") { doc.beginStreamingMessage(id: "m"); r.say(0..<4) }
            r.frames(10)
            r.step("dock grows mid-glide") { r.scrollView.bottomContentInset = 180; r.layout() }
            r.frames(200)
            r.step("scroll up") { r.scroll(by: [-90]) }
            r.step("dock shrinks") { r.scrollView.bottomContentInset = 80; r.layout() }
            r.step("no steering") { r.scrollView.extraBottomScrollPadding = 0; r.layout() }
            r.step("strip above") { doc.shiftScrollOrigin(by: 24) }
            r.step("down") { r.scroll(by: [3000]) }

        case "toggles":
            func toggles(_ label: String) {
                r.step("\(label) hide thinking") { doc.setShowThinking(false, animate: true) }
                r.step("\(label) group") { doc.groupTools = true }
                r.step("\(label) dim notes") { doc.demoteNotes = true }
                r.step("\(label) fold work") { doc.foldsFinishedWork = true }
                r.step("\(label) unfold work") { doc.foldsFinishedWork = false }
                r.step("\(label) undim") { doc.demoteNotes = false }
                r.step("\(label) ungroup") { doc.groupTools = false }
                r.step("\(label) show thinking") { doc.setShowThinking(true, animate: false) }
                r.step("\(label) band") { doc.promptStyle = .band }
                r.step("\(label) wash") { doc.promptStyle = .leftWash }
                r.step("\(label) bigger") {
                    doc.updateAppearance(typography: TypographySnapshot(
                        style: .sansAndMono, size: 17, weight: .regular, codeFamilyAvailable: false,
                        codeFamily: "Menlo"), theme: doc.theme)
                }
                r.step("\(label) smaller") {
                    doc.updateAppearance(typography: TypographySnapshot(
                        style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false,
                        codeFamily: "Menlo"), theme: doc.theme)
                }
            }
            r.step("history") { doc.setItems(history(5), pinToBottom: true); r.layout() }
            toggles("pinned")
            r.step("scroll up") { r.scroll(by: [-700]) }
            toggles("up")
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("ask") { r.ask(6) }
            r.step("runs") { for index in 0..<4 { r.run("c\(index)", lines: 5, open: index == 1) } }
            r.frames(5)
            toggles("streaming")
            r.step("leaves") { doc.setPaneActive(false); r.run("d", lines: 8, open: true) }
            toggles("paused")

        case "reload":
            r.step("history") { doc.setItems(history(5), pinToBottom: true); r.layout() }
            r.step("from the top") { doc.setItems(history(4), pinToBottom: false) }
            r.step("reload") { doc.reloadHistory { for item in history(6) { doc.upsertItem(item) } } }
            r.step("ask") { r.ask(7) }
            r.step("say") { doc.beginStreamingMessage(id: "m"); r.say(0..<3) }
            r.frames(4)
            r.step("replaced mid-glide") {
                doc.replaceHostHistory(showThinking: false) { staged in
                    staged.reloadHistory { for item in history(4) { staged.upsertItem(item) } }
                }
            }
            r.frames(4)
            r.step("scroll up") { r.scroll(by: [-300]) }
            r.step("burst") {
                doc.coalescingProjection(deferringMounts: true) {
                    r.ask(9, pinning: false)
                    for index in 0..<6 { doc.upsertItem(tool("c\(index)")) }
                    doc.appendCompleteMessage(id: "z", markdown: paragraph(1, 40), reveal: false)
                }
            }
            r.step("emptied") { doc.setItems([], pinToBottom: true) }
            r.step("short") { doc.setItems(history(1, answer: 1), pinToBottom: true) }

        case "jumps":
            r.step("history") { doc.setItems(history(8), pinToBottom: true); r.layout() }
            r.step("to turn 3") { doc.scrollToTurn("t3") }
            r.step("to turn 8") { doc.scrollToTurn("t8") }
            r.step("to turn 1 at an offset") { doc.scrollToTurn("t1", offset: 70) }
            r.step("to no turn") { doc.scrollToTurn("none") }
            r.step("to a row") { doc.revealItem(callID: "a5") }
            r.step("to an item") { doc.scrollItemToVisible(at: 12) }
            r.step("to words") { doc.scrollItemToVisible(at: 22, localRange: NSRange(location: 30, length: 5)) }
            r.step("position") { r.notePositions() }
            r.step("bottom") { doc.scrollToBottomAndPin() }
            r.step("position") { r.notePositions() }
            r.step("ask") { r.ask(9) }
            r.step("say") { doc.beginStreamingMessage(id: "m"); r.say(0..<4) }
            r.frames(5)
            r.step("to turn 4 mid-glide") { doc.scrollToTurn("t4") }
            r.frames(3)
            r.step("by the pill") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("grouped row") { doc.groupTools = true }
            r.step("to a row in a group") { doc.revealItem(callID: "b2") }
            r.step("away") { doc.setPaneActive(false) }
            r.step("bottom while away") { doc.scrollToBottomAndPin() }
            r.step("run") { doc.finishStreamingMessage(); r.run("c", lines: 9, open: true) }
            r.step("to turn 2 while away") { doc.scrollToTurn("t2") }

        case "divider":
            r.step("history") { doc.setItems(history(6), pinToBottom: true); r.layout() }
            r.step("divider, no scroll") {
                doc.showUnread(after: .init(prompts: 5, complete: true), scroll: false)
            }
            r.step("divider, scroll") {
                doc.showUnread(after: .init(prompts: 3, complete: true), scroll: true)
            }
            r.step("history again") { doc.setItems(history(6), pinToBottom: true) }
            r.step("rescroll") { doc.revealUnread(rescroll: true) }
            r.step("mid-turn") { doc.showUnread(after: .init(prompts: 2, complete: false), scroll: true) }
            r.step("the answer") {
                doc.showUnread(
                    after: .init(prompts: 5, complete: true), scroll: true, preferAnswer: true,
                    previous: .turn("t2", offset: 40))
            }
            r.step("return") { doc.returnToPreviousPosition() }
            r.step("no more scrolling") { doc.revealUnread(rescroll: true) }
            r.step("tall answer") {
                doc.setItems(history(5) + history(1, from: 6, answer: 14), pinToBottom: true)
                doc.showUnread(
                    after: .init(prompts: 5, complete: true), scroll: true, preferAnswer: true, previous: nil)
            }
            r.step("return with none saved") { doc.returnToPreviousPosition() }
            r.step("reader scrolls first") {
                doc.scrollToBottomAndPin()
                doc.showUnread(after: .init(prompts: 9, complete: true), scroll: true)
                r.scroll(by: [-50])
                doc.reloadHistory { for item in history(10) { doc.upsertItem(item) } }
            }
            r.step("removed") { doc.showUnread(after: nil, scroll: false) }
            r.step("in a group") {
                doc.groupTools = true
                doc.showUnread(after: .init(prompts: 4, complete: false), scroll: true)
            }
            r.step("turned by a jump") {
                doc.showUnread(after: .init(prompts: 4, complete: true), scroll: true)
                doc.scrollToTurn("t9")
                doc.revealUnread(rescroll: true)
            }
            // Before it has a size, the scroll waits.
            r.step("no size") {
                r.resize(height: 0)
                doc.showUnread(after: .init(prompts: 3, complete: true), scroll: true)
            }
            r.step("sized") { r.resize(height: 420) }

        case "search":
            doc.groupTools = true
            r.step("history") { doc.setItems(history(8, answer: 5), pinToBottom: true); r.layout() }
            func find(_ turn: Int, _ query: String, _ role: SearchMatch.Role?) {
                let match = SearchMatch(turnID: "t\(turn)", role: role, terms: SearchTerms(query: query))
                doc.revealSearchMatch(match)
            }
            r.step("in an answer") { find(3, "Paragraph 34", .assistant); r.layout() }
            r.step("in a prompt") { find(6, "Earlier question", .user); r.layout() }
            r.step("in a folded command") { find(2, "b2", .tool); r.layout() }
            r.step("no such turn") { find(99, "nothing", nil); r.layout() }
            r.step("no size") { r.resize(height: 0); find(5, "Paragraph 53", .assistant) }
            r.step("sized") { r.resize(height: 420) }
            r.step("demoted") { doc.demoteNotes = true; find(4, "Looking", .assistant); r.layout() }
            r.step("over a divider") {
                doc.showUnread(after: .init(prompts: 2, complete: true), scroll: true)
                find(7, "Paragraph 72", .assistant)
                doc.revealUnread(rescroll: true)
                r.layout()
            }

        case "peek":
            r.step("history") { doc.setItems(history(3, answer: 14), pinToBottom: true); r.layout() }
            r.step("latest answer") { doc.revealLatestAnswer(); r.layout() }
            r.step("jump") { doc.scrollToBottomAndPin() }
            r.step("into a short card") { doc.openPeek(running: false); r.resize(width: 500, height: 200) }
            r.step("as a peek") { r.scrollView.pausePolicy = .peek }
            r.step("a prompt arrives") { r.ask(4, pinning: false) }
            r.step("says") { doc.beginStreamingMessage(id: "answer"); r.say(0..<12, 30) }
            r.frames(30)
            r.step("reader scrolls") { r.scroll(by: [-80]) }
            r.step("open running") { doc.openPeek(running: true) }
            r.step("open finished") { doc.openPeek(running: false); r.layout() }
            r.step("answer that fits") {
                doc.setItems(history(4), pinToBottom: true)
                r.resize(height: 420)
                doc.revealLatestAnswer(); r.layout()
            }
            r.step("nothing to reveal") {
                doc.setItems(Array(history(4).dropLast(3)), pinToBottom: true)
                doc.revealLatestAnswer(); r.layout()
            }

        case "measuring":
            func perturb(_ label: String) {
                r.step("\(label) off by some") {
                    doc.perturbEstimatedHeightsForTesting(indices: 0..<doc.items.count, delta: 7)
                }
                r.step("\(label) measured") { doc.measureOffscreenRows(budget: 1000) }
                r.step("\(label) above only") {
                    doc.perturbEstimatedHeightsForTesting(indices: 0..<12, delta: -9)
                    doc.measureOffscreenRows(budget: 1000)
                }
            }
            r.step("history") { doc.setItems(history(10), pinToBottom: true); r.layout() }
            r.step("measured") { doc.measureOffscreenRows(budget: 1000) }
            perturb("pinned")
            r.step("scroll up") { r.scroll(by: [-900]) }
            perturb("up")
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("command") { r.ask(11); r.run("a", lines: 12, open: true) }
            r.frames(300)
            r.step("shrinks") { r.run("a", lines: 1, open: true) }
            perturb("slack")
            r.step("leaves") { doc.setPaneActive(false) }
            perturb("paused with slack")
            r.step("drifted from the bottom") {
                doc.setPaneActive(true)
                doc.scrollToBottomAndPin()
                doc.withInsetAdjustmentSuppressed { r.move(by: -100) }
                doc.perturbEstimatedHeightsForTesting(indices: 0..<5, delta: 7)
                doc.measureOffscreenRows(budget: 1000)
            }

        case "detached":
            let parent = r.window.contentView
            r.step("history") { doc.setItems(history(4), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(5) }
            r.step("runs") { for index in 0..<4 { r.run("c\(index)", lines: 6, open: true) } }
            r.frames(5)
            r.step("detached mid-glide") { r.scrollView.removeFromSuperview() }
            r.step("runs off screen") { r.run("d", lines: 9, open: true) }
            r.step("parked") { doc.releaseCachesForParking() }
            r.step("runs parked") { r.run("e", lines: 9, open: true) }
            r.step("back") { parent?.addSubview(r.scrollView); r.layout() }
            r.step("leaves") { doc.setPaneActive(false); r.run("f", lines: 20, open: true) }
            r.step("dwelling") { doc.setPaneActive(true) }
            r.step("detached dwelling") { r.scrollView.removeFromSuperview() }
            r.step("back") { parent?.addSubview(r.scrollView); r.layout() }
            r.step("scroll up") { r.scroll(by: [-250]) }
            r.step("parked while up") { r.scrollView.removeFromSuperview(); doc.releaseCachesForParking() }
            r.step("narrower, back") { r.resize(width: 520); parent?.addSubview(r.scrollView); r.layout() }

        case "reader-toggles":
            func toggle(_ id: String) { doc.toggleExpansionForAccessibility(id: id) }
            r.step("history") { doc.setItems(history(4), pinToBottom: true); r.layout() }
            r.step("ask") { r.ask(5) }
            r.step("runs") { r.run("c", lines: 30); r.run("d", running: true, lines: 6) }
            r.frames(200)
            r.step("opens a running one") { toggle("d") }
            r.frames(30)
            r.step("opens a settled one") { toggle("c") }
            r.step("reads on") { r.scroll(by: [300]) }
            r.step("closes it from below") { toggle("c") }
            r.step("jump") { doc.scrollToBottomAndPin(byReader: true) }
            r.step("closes the running one") { toggle("d") }
            r.step("edit") {
                let patch = (1...30).map { "+line \($0)" }.joined(separator: "\n")
                doc.upsertItem(row("e", .diff(DiffPayload(
                    callID: "e", path: "a.swift", operation: "edit", patch: patch, added: 30, removed: 0,
                    isPreview: false, truncated: false, depth: 0), isExpanded: false)))
            }
            r.step("opens the edit") { toggle("e") }
            r.step("reads on") { r.scroll(by: [500]) }
            r.step("closes the edit") { toggle("e") }
            r.step("groups") { doc.groupTools = true }
            r.step("opens a group") { doc.items.filter { $0.kind == .toolGroup }.last.map { toggle($0.id) } }
            r.step("closes a group") { doc.items.filter { $0.kind == .toolGroup }.last.map { toggle($0.id) } }

        case "wheel":
            r.step("history") { doc.setItems(history(5), pinToBottom: true); r.layout() }
            r.step("a point up") { r.move(by: -1) }
            r.step("a notch up") { r.move(by: -10) }
            r.step("down") { r.move(by: 4) }
            r.step("to the end") { r.move(by: 100) }
            r.step("small live scrolls") { r.scroll(by: [-3, -3]) }
            r.step("back within reach") { r.scroll(by: [2]) }
            r.step("a page up") { r.move(by: -400) }
            r.step("another") { r.move(by: -400) }
            r.step("half back") { r.move(by: 500) }
            r.step("overshoot") {
                doc.handleWillStartLiveScroll()
                r.clip.setBoundsOrigin(CGPoint(x: 0, y: doc.frame.height - r.clip.bounds.height + 30))
                r.clip.setBoundsOrigin(CGPoint(x: 0, y: doc.frame.height - r.clip.bounds.height))
                doc.handleDidEndLiveScroll()
            }
            r.step("away") { doc.setPaneActive(false) }
            r.step("moved up while away") { r.move(by: -60) }
            r.step("moved down while away") { r.move(by: 60) }

        default:
            Issue.record("no scenario \(name)")
        }
    }

    @MainActor private static func wander(seed: UInt64, _ r: Recorder) {
        // SplitMix64, so a seed means the same walk everywhere.
        var state = seed &* 0x9E37_79B9_7F4A_7C15
        func next(_ count: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(count))
        }
        let doc = r.doc
        var turn = 5, call = 0, message = 0
        var open: [String] = []
        let footer = NSView()
        r.step("history") { doc.setItems(history(4), pinToBottom: true); r.layout() }
        r.step("ask") { r.ask(turn) }
        for index in 0..<220 {
            let action = next(34), size = next(5)
            r.step("\(index)/\(action)") {
                switch action {
                case 0, 1, 2, 3:
                    if !doc.liveTurn.isStreaming { turn += 1; r.ask(turn, pinning: size > 1) }
                    if message % 2 == 0 { message += 1; doc.beginStreamingMessage(id: "w\(message)") }
                    r.say(index..<index + 1 + size, 10 + size * 8)
                case 4, 5, 6:
                    if message % 2 == 1 { message += 1; doc.finishStreamingMessage() }
                    call += 1
                    open.append("c\(call)")
                    r.run("c\(call)", running: true, lines: size * 3, open: size > 2)
                case 7, 8, 9:
                    if !open.isEmpty { r.run(open.removeFirst(), lines: size, open: size > 2) }
                case 10, 11, 12, 13:
                    for _ in 0...(size * 12) { doc.stepDisplayLinkForTesting(dt: 1.0 / 60) }
                case 14: r.scroll(by: [-CGFloat(20 + size * 70)])
                case 15: r.scroll(by: [CGFloat(20 + size * 200)])
                case 16: r.move(by: CGFloat(size - 2) * 45)
                case 17: doc.setPaneActive(false, forcePause: size == 0)
                case 18, 19: doc.setPaneActive(true)
                case 20: doc.completeResumingDwellIfNeeded()
                case 21: r.resize(width: CGFloat(480 + size * 60))
                case 22: r.resize(height: CGFloat(260 + size * 70))
                case 23: doc.finishWidthSettling()
                case 24: doc.groupTools.toggle()
                case 25: size > 2 ? doc.demoteNotes.toggle() : doc.foldsFinishedWork.toggle()
                case 26: doc.setShowThinking(!doc.showThinking, animate: size > 2)
                case 27: doc.scrollToBottomAndPin(byReader: size > 1)
                case 28: doc.scrollToTurn("t\(1 + next(turn))")
                case 29:
                    doc.finishStreamingTurn(status: .complete)
                    if message % 2 == 1 { message += 1 }
                case 30:
                    doc.installResultFooter(footer)
                    doc.setResultFooterHeight(CGFloat(size * 90))
                case 31: doc.setTurnLive(!doc.isTurnLive) { _ in NSView() }
                case 32:
                    doc.showUnread(
                        after: .init(prompts: 1 + next(turn), complete: size > 1), scroll: size > 0,
                        preferAnswer: size > 3, previous: .turn("t2", offset: 10))
                default:
                    if size == 0 { doc.setItems(doc.rawItems, pinToBottom: true) } else { doc.measureOffscreenRows(budget: 1000) }
                }
            }
        }
    }
}
