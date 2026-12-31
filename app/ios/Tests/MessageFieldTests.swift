import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@MainActor struct MessageFieldTests {
    @Observable final class Model {
        var isTyping = false
        var text = "A draft"
        var isEnabled = true
    }

    private struct Screen: View {
        @Bindable var model: Model

        var body: some View {
            MessageField(
                placeholder: "Message", text: $model.text, lines: 1...8, attachments: nil,
                focus: $model.isTyping)
                .disabled(!model.isEnabled)
        }
    }

    private func host(_ model: Model) async throws -> (UIWindow, MessageTextView) {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Screen(model: model))
        window.makeKeyAndVisible()
        var field: MessageTextView?
        try await until { field = Self.field(in: window); return field != nil }
        return (window, try #require(field))
    }

    private static func field(in view: UIView) -> MessageTextView? {
        view as? MessageTextView ?? view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    private func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<200 where !isDone() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isDone())
    }

    /// Changing the first responder inside SwiftUI's own update asks it for the responders it
    /// is still working out. Under a long conversation it went round in circles until iOS
    /// killed the app. That takes a real transcript, so look for the cause instead.
    @Test func focusNeverMovesInsideAnUpdate() async throws {
        let model = Model()
        let (window, field) = try await host(model)
        defer { window.isHidden = true }
        var moves = 0, movesInUpdate = 0
        let center = NotificationCenter.default
        let watchers = [UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification].map {
            center.addObserver(forName: $0, object: field, queue: nil) { _ in
                moves += 1
                if Thread.callStackSymbols.contains(where: { $0.contains("updateUIView") }) { movesInUpdate += 1 }
            }
        }
        defer { watchers.forEach(center.removeObserver) }

        model.isTyping = true
        try await until { field.isFirstResponder }
        model.isTyping = false
        try await until { !field.isFirstResponder }
        // Dictation and a fork under way disable the box while the keyboard is up.
        model.isTyping = true
        try await until { field.isFirstResponder }
        model.isEnabled = false
        try await until { !field.isEditable && !field.isFirstResponder }
        #expect(!model.isTyping)
        #expect(moves >= 4)
        #expect(movesInUpdate == 0)
        #expect(field.text == "A draft")
    }

    /// Quoting while dictating asks for the keyboard when the box is off.
    @Test func aBoxThatIsOffGetsTheKeyboardOnceItIsOn() async throws {
        let model = Model()
        model.isEnabled = false
        let (window, field) = try await host(model)
        defer { window.isHidden = true }
        model.isTyping = true
        try await Task.sleep(for: .milliseconds(200))
        #expect(!field.isFirstResponder)
        model.isEnabled = true
        try await until { field.isFirstResponder && field.isEditable }
    }

    @Test(arguments: ["A draft with speech", "Yes"])
    func lockKeepsVisibleDictationThroughKeyboardRollback(_ visible: String) async throws {
        let model = Model()
        let (window, field) = try await host(model)
        defer { window.isHidden = true }
        field.becomeFirstResponder()
        #expect(UIApplication.shared.isIdleTimerDisabled)
        field.text = visible
        let center = NotificationCenter.default
        center.post(name: UIApplication.willResignActiveNotification, object: UIApplication.shared)
        #expect(model.text == visible)
        field.text = "A draft"
        field.delegate?.textViewDidChange?(field)
        center.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
        #expect(field.text == visible)
        field.text = ""
        field.delegate?.textViewDidChange?(field)
        #expect(model.text.isEmpty)
    }

    @Test func theLatestFocusWins() async throws {
        let model = Model()
        let (window, field) = try await host(model)
        defer { window.isHidden = true }
        field.becomeFirstResponder()
        #expect(model.isTyping)
        model.isTyping = false
        window.layoutIfNeeded()
        model.isTyping = true
        try await Task.sleep(for: .milliseconds(200))
        #expect(field.isFirstResponder && model.isTyping)
    }
}
