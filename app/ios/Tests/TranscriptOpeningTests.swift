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
        // Also those that are far from the screen, and so not in the window.
        let inside = ((view as? Holder).map { [$0.held] } ?? view.subviews).flatMap { views(kind, in: $0) }
        return ((view as? Kind).map { [$0] } ?? []) + inside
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
        _ rows: [[String: Any]], isWorking: Bool = false, prepare: @MainActor (Gateway) -> Void = { _ in },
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
        prepare(gateway)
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

    /// What is far from the screen only holds its place, which must be as large as what comes there.
    @Test func picturesAreFetchedAsTheyComeNearAndMoveNothing() async throws {
        let rows: [[String: Any]] = (1...12).flatMap { number -> [[String: Any]] in
            var turn = Self.turn(number, paragraphs: 3)
            turn[1]["text"] = (turn[1]["text"] as! String) + "\n\n![a](/tmp/\(number).png)\n\n"
                + "```chart\nbar | Time \(number) | s\nrun,before\na,3\nb,5\n```\n\n"
                + "```compare\nBefore: /tmp/b\(number).png | x\nAfter: /tmp/c\(number).png | y\n```"
            turn[1]["media"] = ["", "b", "c"].map {
                ["path": "/tmp/\($0)\(number).png", "bytes": 9, "stamp": "1", "width": 1600, "height": 1000]
            }
            return turn
        }
        // One that fails is shown another way, which is larger.
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 10)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 16, height: 10)) }
        var asked: Set<String> = []
        try await open(rows, prepare: { gateway in
            gateway.media.fetch = { file, _ in
                asked.insert(file.path)
                return .data(picture, total: picture.count)
            }
        }) { _, window, answer in
            try await until { answer(1) != nil && asked.contains("/tmp/12.png") }
            try await Task.sleep(for: .milliseconds(500))
            #expect(asked.isDisjoint(with: ["/tmp/1.png", "/tmp/b1.png", "/tmp/c1.png"]))
            let page = try #require(views(UIScrollView.self, in: window).first { !($0 is UITextView) && $0.contentSize.height > 5000 })
            let height = page.contentSize.height
            while page.contentOffset.y > 0 {
                page.contentOffset.y = max(0, page.contentOffset.y - 300)
                try await Task.sleep(for: .milliseconds(30))
                #expect(page.contentSize.height == height)
            }
            try await until { asked.isSuperset(of: ["/tmp/1.png", "/tmp/b1.png", "/tmp/c1.png"]) }
        }
    }

    @Test func aPictureThatChangedWhileItShowsIsFetchedAgain() async throws {
        func rows(_ stamp: String) -> [[String: Any]] {
            [["id": "ask 1", "kind": "prompt", "text": "Question"],
             ["id": "answer 1", "kind": "answer", "final": true, "text": "Answer 1 begins.\n\n![a](/tmp/a.png)",
              "media": [["path": "/tmp/a.png", "bytes": 9, "stamp": stamp, "width": 160, "height": 100]]]]
        }
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 10)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 16, height: 10)) }
        var asked: [String?] = []
        try await open(rows("1"), prepare: { gateway in
            gateway.media.fetch = { file, _ in
                asked.append(file.stamp)
                return .data(picture, total: picture.count)
            }
        }) { mac, window, _ in
            @MainActor func shown() -> Bool { views(NearPicture.View.self, in: window).contains { $0.image != nil } }
            try await until { shown() }
            #expect(asked == ["1"])
            mac.push(["type": "rows", "session": "s", "rows": rows("2")])
            try await until { asked == ["1", "2"] && shown() }
        }
    }

    private static let long = (1...30).flatMap { number -> [[String: Any]] in
        var turn = turn(number, paragraphs: 6)
        turn[1]["text"] = (turn[1]["text"] as! String) + "\n\n" + (1...12).map { "- Point \($0) of \(number)" }.joined(separator: "\n")
        return turn
    }

    @Test func textIsThereWhereverThePageJumpsTo() async throws {
        try await open(Self.long) { _, window, answer in
            try await until { answer(1) != nil }
            try await Task.sleep(for: .seconds(3))
            let page = try #require(views(UIScrollView.self, in: window).first { !($0 is UITextView) && $0.contentSize.height > 5000 })
            let all = views(Holder.self, in: window)
            #expect(all.filter { !$0.isNear }.count > all.count / 2)
            for part in [0.1, 0.9, 0.4, 0.0, 0.7] {
                page.contentOffset.y = (page.contentSize.height - page.bounds.height) * part
                // What the next frame shows.
                window.layoutIfNeeded()
                CATransaction.flush()
                let shown = views(Holder.self, in: window).filter { holder in
                    holder.window != nil && holder.convert(holder.bounds, to: page).intersects(page.bounds)
                }
                #expect(shown.count > 5)
                #expect(shown.allSatisfy { $0.isNear && $0.held.superview === $0 && $0.held.frame == $0.bounds })
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    @Test func aSelectionStaysWhileItsTextIsFarAway() async throws {
        try await open(Self.long) { _, window, answer in
            try await until { answer(1) != nil }
            try await Task.sleep(for: .seconds(1))
            let page = try #require(views(UIScrollView.self, in: window).first { !($0 is UITextView) && $0.contentSize.height > 5000 })
            page.contentOffset.y = page.contentSize.height - page.bounds.height
            try await Task.sleep(for: .milliseconds(300))
            let text = try #require(answer(30))
            text.selectedRange = NSRange(location: 0, length: 6)
            page.contentOffset.y = 0
            try await Task.sleep(for: .seconds(3))
            #expect(text.window != nil && text.selectedRange.length == 6)
            #expect(answer(20)?.window == nil)
        }
    }

    @Test func whatIsFarFromTheScreenIsLaidOutForANewWidth() async throws {
        try await open(Self.long) { _, window, answer in
            try await until { answer(1) != nil }
            try await Task.sleep(for: .seconds(3))
            let page = try #require(views(UIScrollView.self, in: window).first { !($0 is UITextView) && $0.contentSize.height > 5000 })
            let wide = page.contentSize.height, frame = window.frame
            window.frame.size.width = 320
            try await Task.sleep(for: .seconds(1))
            let narrow = page.contentSize.height
            #expect(narrow > wide + 500)
            // Nothing is another height once it comes near.
            for part in stride(from: 1.0, through: 0, by: -0.05) {
                page.contentOffset.y = (page.contentSize.height - page.bounds.height) * part
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(abs(page.contentSize.height - narrow) < 1)
            window.frame = frame
            try await Task.sleep(for: .seconds(1))
            #expect(abs(page.contentSize.height - wide) < 1)
        }
    }

    private struct Presenting: View, Equatable {
        @State private var isShown = false
        nonisolated static func == (a: Self, b: Self) -> Bool { true }
        var body: some View {
            Text("Item").task { isShown = true }.sheet(isPresented: $isShown) { Text("Sheet") }
        }
    }

    @Test func anItemOpensItsSheets() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: HostedItem(content: Presenting(), isGrowing: false).environment(\.pageWatch, PageWatch()))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func presented(from controller: UIViewController?) -> Bool {
            guard let controller else { return false }
            return controller.presentedViewController != nil || controller.children.contains(where: presented)
        }
        try await until { presented(from: window.rootViewController) }
    }

    /// How long the main thread works for each frame of a scroll past pictures, clips, charts and
    /// drawings, written to the file `PCODE_SCROLL_BENCH` names. See dev/ios.md.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PCODE_SCROLL_BENCH"] != nil))
    func scrollPastMedia() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PCODE_SCROLL_BENCH"])
        let kind = ProcessInfo.processInfo.environment["PCODE_SCROLL_KIND"] ?? "all"
        /// A picture of noise, as large as a screenshot, which is slow to decode and doesn't compress.
        func png(_ seed: Int) -> Data {
            let size = CGSize(width: 1600, height: 1000)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                for x in 0..<80 {
                    for y in 0..<50 {
                        UIColor(hue: CGFloat((x * 7 + y * 13 + seed * 31) % 100) / 100, saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
                        context.fill(CGRect(x: x * 20, y: y * 20, width: 20, height: 20))
                    }
                }
            }
        }
        let pictures = (0..<6).map(png)
        let chart = "```chart\nbar | Time | s\nrun,before,after\na,3,2\nb,5,4\nc,8,3\n```"
        let drawing = "```svg\n<svg>\n<row><box id=\"a\" color=\"accent\">One</box><box id=\"b\">Two</box></row>\n<arrow from=\"a\" to=\"b\"/>\n</svg>\n```"
        let environment = ProcessInfo.processInfo.environment
        // A real conversation, as `mobile_transcript.py` makes its rows.
        let given = try environment["PCODE_SCROLL_ROWS"].map {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(filePath: $0))) as? [[String: Any]])
        }
        let rows: [[String: Any]] = given ?? (1...40).flatMap { number -> [[String: Any]] in
            var turn = Self.turn(number, paragraphs: 4)
            func file(_ name: String, _ bytes: Int) -> [String: Any] {
                ["path": "/tmp/\(name)", "bytes": bytes, "stamp": "1", "width": 1600, "height": 1000]
            }
            let names = ["a\(number).png", "b\(number).png", "c\(number).png", "d\(number).mp4"]
            var parts = [turn[1]["text"] as! String, "- one `thing`\n- another **thing**\n- a third"]
            if kind == "all" || kind == "pictures" {
                parts += ["![a](/tmp/\(names[0]))", "```compare\nBefore: /tmp/\(names[1]) | x\nAfter: /tmp/\(names[2]) | y\n```"]
            }
            if kind == "all" || kind == "video" { parts += ["![d](/tmp/\(names[3]))"] }
            if kind == "all" || kind == "figures" { parts += [chart, drawing] }
            turn[1]["text"] = parts.joined(separator: "\n\n")
            turn[1]["media"] = names.map { file($0, 200_000) }
            return turn
        }
        try await open(rows, prepare: { gateway in
            gateway.media.fetch = { file, _ in
                try? await Task.sleep(for: .milliseconds(20))
                guard file.kind == .image else { return .refused("No clip.") }
                if given != nil, let data = try? Data(contentsOf: URL(filePath: file.path)) { return .data(data, total: data.count) }
                let data = pictures[abs(file.path.hashValue) % pictures.count]
                return .data(data, total: data.count)
            }
            gateway.media.fetchPoster = { file in pictures[abs(file.path.hashValue) % pictures.count] }
        }) { _, window, answer in
            if given == nil { try await until { answer(1) != nil } } else { try await Task.sleep(for: .seconds(6)) }
            try await Task.sleep(for: .seconds(2))
            let page = try #require(views(UIScrollView.self, in: window).first { !($0 is UITextView) && $0.contentSize.height > 5000 })
            var report = ["content \(page.contentSize.height) texts \(views(UITextView.self, in: window).count)"]
            for pass in ["up cold", "down", "up warm"] {
                try pass.write(toFile: path + ".pass", atomically: true, encoding: .utf8)
                let meter = FrameMeter(page, step: pass == "down" ? 60 : -60)
                while !meter.isDone { try await Task.sleep(for: .milliseconds(100)) }
                try zip(meter.offsets, meter.work).map { "\(Int($0)),\(String(format: "%.2f", $1 * 1000))" }
                    .joined(separator: "\n").write(toFile: "\(path).\(pass).csv", atomically: true, encoding: .utf8)
                let sorted = meter.work.sorted()
                func at(_ part: Double) -> String { String(format: "%.1f", sorted[Int(Double(sorted.count - 1) * part)] * 1000) }
                let late = sorted.filter { $0 > 1.0 / 120 }.count
                report.append("\(pass): \(sorted.count) frames, ms median \(at(0.5)) p95 \(at(0.95)) p99 \(at(0.99)) max \(at(1)), \(late) over 8.3 ms")
            }
            // Starting and stopping is work of its own.
            let meter = FrameMeter(page, step: 0)
            for turn in 0..<20 {
                page.setContentOffset(CGPoint(x: 0, y: 3000 + CGFloat(turn % 2) * 300), animated: true)
                try await Task.sleep(for: .milliseconds(600))
            }
            meter.finish()
            let worst = meter.work.sorted().suffix(40).map { String(format: "%.0f", $0 * 1000) }
            report.append("20 starts and stops: worst frames, ms \(worst.joined(separator: " "))")
            try report.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

/// Scrolls a page by as much on each frame, and times what the main thread does until it rests again.
@MainActor private final class FrameMeter: NSObject {
    private(set) var work: [Double] = []
    private(set) var offsets: [CGFloat] = []
    private(set) var isDone = false
    private let page: UIScrollView
    private let step: CGFloat
    /// Its own time, which other work on the machine adds nothing to.
    private var began: UInt64?
    private static var now: UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    init(_ page: UIScrollView, step: CGFloat) {
        (self.page, self.step) = (page, step)
        super.init()
        let rest = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max) { _, _ in
            MainActor.assumeIsolated {
                guard let began = self.began else { return }
                self.work.append(Double(Self.now - began) / 1e9)
                self.began = nil
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), rest, .commonModes)
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        stop = { link.invalidate(); CFRunLoopRemoveObserver(CFRunLoopGetMain(), rest, .commonModes) }
    }

    private var stop: () -> Void = {}

    func finish() {
        stop()
        isDone = true
    }

    @objc private func tick() {
        // Something else moves it.
        if step == 0 { return began = Self.now }
        let top = -page.adjustedContentInset.top
        let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
        let to = min(end, max(top, page.contentOffset.y + step))
        guard to != page.contentOffset.y else {
            return finish()
        }
        began = Self.now
        offsets.append(to)
        page.contentOffset.y = to
    }
}
