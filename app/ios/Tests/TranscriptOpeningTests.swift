import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@MainActor struct TranscriptOpeningTests {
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
}
