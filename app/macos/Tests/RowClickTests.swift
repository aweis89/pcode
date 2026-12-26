import AppKit
import Combine
import SwiftUI
import Testing
@testable import Pcode

/// A sidebar row opens on the first click, whatever the list does while the button is down.
@MainActor
@Suite(.serialized)
struct RowClickTests {
    final class Model: ObservableObject {
        @Published var peeked = false
        @Published var pushedDown = false
        @Published var replaced = false
        @Published var unread = false
        var opened = 0
        var done = 0
    }

    struct Host: View {
        @ObservedObject var model: Model

        private var row: some View {
            SessionRow(
                title: "Session", folderName: "project", activity: .idle, unread: model.unread,
                isPeeked: model.peeked, flatSection: .todo,
                onSelect: { model.opened += 1 }, doneAction: .markDone, onDone: { model.done += 1 }
            ) { EmptyView() }
        }

        var body: some View {
            VStack(spacing: 2) {
                if model.pushedDown { Color.clear.frame(height: 80) }
                ZStack {
                    if model.replaced { row.transition(.identity) } else { row.transition(.identity) }
                }
                Spacer(minLength: 0)
            }
            .frame(width: 240, height: 200)
        }
    }

    enum Change: CaseIterable { case none, peeked, unread, movedAway, replaced }

    /// Presses at `press` (from the bottom left; the row is at the top), makes the change, and
    /// lets go at `release`.
    private func click(
        _ change: Change = .none, settle: TimeInterval = 0.05,
        press: NSPoint = NSPoint(x: 100, y: 183), release: NSPoint? = nil
    ) -> Model {
        let model = Model()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(model: model))
        window.orderBack(nil)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        func send(_ type: NSEvent.EventType, at point: NSPoint) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return }
            window.sendEvent(event)
            if settle > 0 { RunLoop.main.run(until: Date().addingTimeInterval(settle)) }
        }
        send(.leftMouseDown, at: press)
        switch change {
        case .none: break
        case .peeked: model.peeked = true
        case .unread: model.unread = true
        case .movedAway: model.pushedDown = true
        case .replaced: model.replaced = true
        }
        if settle > 0 { RunLoop.main.run(until: Date().addingTimeInterval(settle)) }
        if let release { send(.leftMouseDragged, at: release) }
        send(.leftMouseUp, at: release ?? press)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return model
    }

    @Test(.timeLimit(.minutes(1)), arguments: Change.allCases, [0, 0.05])
    func opensOnce(change: Change, settle: TimeInterval) {
        #expect(click(change, settle: settle).opened == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func opensOnceWhenReleasedOffTheRow() {
        #expect(click(release: NSPoint(x: 100, y: 40)).opened == 1)
    }

    /// The checkmark finishes a session, so it waits for the release and never opens the row.
    @Test(.timeLimit(.minutes(1)))
    func doneButtonStillActsOnReleaseAlone() {
        let checkmark = NSPoint(x: 225, y: 172)
        let clicked = click(press: checkmark)
        #expect(clicked.done == 1)
        #expect(clicked.opened == 0)
        let abandoned = click(press: checkmark, release: NSPoint(x: 100, y: 40))
        #expect(abandoned.done == 0)
        #expect(abandoned.opened == 0)
    }
}
