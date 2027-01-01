import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

/// One at a time: they time what happens on the main thread.
@Suite(.serialized) @MainActor struct TranscriptOpeningTests {
    private func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<1500 where !isDone() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isDone())
    }

    private func views<Kind: UIView>(_ kind: Kind.Type, in view: UIView) -> [Kind] {
        (view as? Kind).map { [$0] } ?? view.subviews.flatMap { views(kind, in: $0) }
    }

    private static let paragraph = String(repeating: "Some words of an answer. ", count: 12)

    private static func turn(_ number: Int, ask: String = "Question", paragraphs: Int = 10) -> [[String: Any]] {
        [["id": "ask \(number)", "kind": "prompt", "text": ask],
         ["id": "answer \(number)", "kind": "answer", "final": true,
          "text": (["Answer \(number) begins."] + Array(repeating: paragraph, count: paragraphs))
              .joined(separator: "\n\n")]]
    }

    /// Opens a conversation of `rows` and calls `check` once it shows, with a way to find the
    /// start of an answer.
    private func open(
        _ rows: [[String: Any]], isWorking: Bool = false,
        check: @MainActor (FakeMac, UIWindow, @MainActor (Int) -> UITextView?) async throws -> Void
    ) async throws {
        let mac = try FakeMac(), key = PhoneKey()
        defer { mac.stop() }
        (mac.rows, mac.isWorking) = (rows, isWorking)
        let suite = "opening-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let address = try await mac.start()
        let server = try #require(Server(address: address, access: Access(computer: mac.publicKey, code: "c")))
        let gateway = Gateway(defaults: defaults, phoneKey: { key })
        gateway.connect(to: server)
        defer { gateway.disconnect() }
        try await until { gateway.status == .connected }

        gateway.show("s")
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { TranscriptView(session: "s") }
            .environment(gateway)
            .environment(ServerStore(defaults: defaults, keychain: Keychain(service: suite))))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await until { gateway.trail.lines.contains { $0.contains(" shown s") } }
        try await check(mac, window) { number in
            views(UITextView.self, in: window).first { $0.text == "Answer \(number) begins." }
        }
    }

    /// The turns before the last ones are laid out once those show, a batch at a time. The last
    /// turn is long, or a pasted log that is folded with next to nothing under it.
    @Test(arguments: [("Question", 10), (String(repeating: "A line of a log.\n", count: 400), 0)])
    func olderTurnsComeInAboveWithoutMovingWhatIsRead(ask: String, paragraphs: Int) async throws {
        let rows = (1...9).flatMap { Self.turn($0) } + Self.turn(10, ask: ask, paragraphs: paragraphs)
        try await open(rows) { _, window, answer in
            @MainActor func top() -> CGFloat? { answer(10).map { $0.convert($0.bounds, to: window).minY } }
            let start = try #require(top())
            #expect(start > 0 && start < window.bounds.height)
            #expect(answer(1) == nil)
            try await until { answer(1) != nil }
            // The last batch is the one whose task ends as it comes in.
            try await Task.sleep(for: .milliseconds(500))
            let end = try #require(top())
            #expect(abs(end - start) < 1, "from \(start) to \(end)")
        }
    }

    @Test func turnsStayWhileTheAnswerBelowThemGrows() async throws {
        var rows = (1...10).flatMap { Self.turn($0) }
        rows += [["id": "ask 11", "kind": "prompt", "text": "Question"],
                 ["id": "answer 11", "kind": "answer", "state": "running", "final": false,
                  "text": "Answer 11 begins."]]
        try await open(rows, isWorking: true) { mac, window, answer in
            // Only the end is laid out while it is being followed.
            #expect(answer(10) != nil && answer(1) == nil)
            for _ in 0..<30 {
                mac.push(["type": "rows", "session": "s", "rows": [], "appended": ["answer 11": "\n\n" + Self.paragraph]])
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(answer(10) != nil)
            // Following stopped where the answer begins, and the rest came in above it.
            try await until { answer(1) != nil }
            try await Task.sleep(for: .milliseconds(500))
            let start = try #require(answer(11).map { $0.convert($0.bounds, to: window).minY })
            #expect(start > 0 && start < window.bounds.height / 3)
        }
    }

    /// A note longer than the page stops following as an answer would, until work follows it.
    /// Then the page goes past it, and stops where the answer starts.
    @Test func followingPassesNotesAndStopsAtTheAnswer() async throws {
        let asked: [[String: Any]] = (1...3).flatMap { Self.turn($0) } + [["id": "ask 4", "kind": "prompt", "text": "Question"]]
        try await open(asked, isWorking: true) { mac, window, answer in
            let height = window.bounds.height
            func push(_ rows: [[String: Any]], appended: [String: String] = [:]) {
                mac.push(["type": "rows", "session": "s", "rows": rows, "appended": appended])
            }
            func call(_ state: String) -> [String: Any] {
                ["id": "call", "kind": "tool", "state": state, "text": "make", "label": "Ran: make"]
            }
            @MainActor func top(_ number: Int) -> CGFloat? {
                answer(number).map { $0.convert($0.bounds, to: window).minY }
            }
            /// Says more than a page, and returns where it starts once the view has come to rest.
            @MainActor func say(_ number: Int) async throws -> CGFloat {
                push([["id": "answer \(number)", "kind": "answer", "state": "running", "final": false,
                       "text": "Answer \(number) begins."]])
                for _ in 0..<12 {
                    push([], appended: ["answer \(number)": "\n\n" + Self.paragraph])
                    try await Task.sleep(for: .milliseconds(100))
                }
                try await Task.sleep(for: .seconds(1))
                return try #require(top(number))
            }
            let note = try await say(4)
            #expect(note > 0 && note < height / 3)
            let said = (["Answer 4 begins."] + Array(repeating: Self.paragraph, count: 12)).joined(separator: "\n\n")
            push([["id": "answer 4", "kind": "answer", "state": "done", "final": false, "muted": true, "text": said],
                  call("running")])
            try await Task.sleep(for: .seconds(1))
            #expect(top(4).map { $0 < 0 } != false)
            push([call("done")])
            let start = try await say(5)
            #expect(start > 0 && start < height / 3)
        }
    }

    private static let streamed = """
        Here is what changed in the way the text arrives, and why it looks steadier than it did \
        before. The words come in from the Mac ten times a second, a few at a time.

        ## What was wrong

        Each line that came in started a scroll of its own, so the page sped up and stopped \
        again with every line. A new paragraph showed all at once.

        - The first item is short.
        - The second one takes more than a line at the width of a phone, so it wraps here.
        - The third is **bold** in the middle and has `code` at the end.

        ## What it does now

        One scroll goes on for as long as text keeps coming, and it slows down gently at the \
        end. Paragraphs, headings and lists are all written out in the order they are read.

        Another paragraph goes here, so the page has some way to go before the answer begins \
        at the top of the screen and following stops there, as it always has done.

        And this is the last one. It ends the answer, and nothing should jump when it does.
        """

    /// Following rests with the end of the answer right above the message box.
    @Test func followingEndsAboveTheMessageBox() async throws {
        let rows = (1...3).flatMap { Self.turn($0) }
            + [["id": "ask 4", "kind": "prompt", "text": "Question"],
               ["id": "answer 4", "kind": "answer", "state": "running", "final": false, "text": "Answer 4 begins."]]
        try await open(rows, isWorking: true) { mac, window, answer in
            func bottom(_ view: UIView) -> CGFloat { view.convert(view.bounds, to: window).maxY }
            let first = try #require(answer(4))
            try await Task.sleep(for: .milliseconds(500))
            let before = bottom(first)
            mac.push(["type": "rows", "session": "s", "rows": [], "appended": ["answer 4": "\n\n" + Self.paragraph]])
            var last: UITextView? { views(UITextView.self, in: window).filter { $0.text.hasPrefix("Some words") }.max { bottom($0) < bottom($1) } }
            try await until { bottom(first) < before - 50 && last?.layer.mask == nil }
            try await Task.sleep(for: .seconds(1))
            let end = bottom(try #require(last))
            #expect(abs(end - before) < 2, "\(end), not \(before)")
            #expect(last?.layer.mask == nil)
        }
    }

    /// Where the page is at each frame while an answer comes in as the Mac sends one.
    @Test func followingAnAnswerScrollsSteadily() async throws {
        final class Sampler: NSObject {
            let page: UIScrollView
            var samples: [(at: Double, y: CGFloat)] = []
            /// Texts under the message box that show before the reader can see them come in.
            var early: Set<String> = []
            init(_ page: UIScrollView) { self.page = page }
            @objc func tick(_ link: CADisplayLink) {
                samples.append((link.targetTimestamp, (page.layer.presentation() ?? page.layer).bounds.minY))
                let fold = page.bounds.maxY - page.adjustedContentInset.bottom
                for text in texts(page) where text.layer.mask == nil {
                    if text.convert(text.bounds, to: page).minY > fold + 2 { early.insert(text.text) }
                }
            }
            private func texts(_ view: UIView) -> [UITextView] {
                (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(texts)
            }
        }
        let rows = (1...3).flatMap { Self.turn($0) }
            + [["id": "ask 4", "kind": "prompt", "text": "Question"],
               ["id": "answer 4", "kind": "answer", "state": "running", "final": false, "text": "Answer 4 begins."]]
        try await open(rows, isWorking: true) { mac, window, _ in
            try await Task.sleep(for: .seconds(1))
            let page = try #require(views(UIScrollView.self, in: window).first { !($0 is UITextView) })
            let sampler = Sampler(page)
            let link = CADisplayLink(target: sampler, selector: #selector(Sampler.tick))
            link.add(to: .main, forMode: .common)
            defer { link.invalidate() }
            var rest = Substring("\n\n" + Self.streamed)
            while !rest.isEmpty {
                mac.push(["type": "rows", "session": "s", "rows": [], "appended": ["answer 4": String(rest.prefix(32))]])
                rest = rest.dropFirst(32)
                try await Task.sleep(for: .milliseconds(100))
            }
            try await Task.sleep(for: .seconds(2))
            if let path = ProcessInfo.processInfo.environment["PCODE_SCROLL_TRACE"] {
                let trace = sampler.samples.map { "\($0.at),\($0.y)" }.joined(separator: "\n")
                try trace.write(toFile: path, atomically: true, encoding: .utf8)
            }
            #expect(sampler.early.isEmpty)
            let moves = zip(sampler.samples, sampler.samples.dropFirst()).map { ($1.y - $0.y, $1.at - $0.at) }
            // Older turns come in above once following has stopped: no more than a screen is scrolled.
            let following = moves.prefix { $0.0 < window.bounds.height / 2 }
            #expect(following.reduce(0) { $0 + $1.0 } > 200)
            #expect(following.allSatisfy { $0.0 > -1 }, "It went back")
            // A line is 22 points high, and it used to come in all at once.
            let jumps = following.filter { $0.1 < 0.02 && $0.0 > 15 }
            #expect(jumps.isEmpty, "\(jumps)")
        }
    }
}
