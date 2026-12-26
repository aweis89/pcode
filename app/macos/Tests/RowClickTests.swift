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
        var sandbox = 0
        var sandboxUse: GUISandboxUse? = nil
    }

    struct Host: View {
        @ObservedObject var model: Model

        private var row: some View {
            SessionRow(
                title: "Session", folderName: "project", activity: .idle, unread: model.unread,
                isPeeked: model.peeked, sandboxUse: model.sandboxUse,
                onOpenSandbox: { model.sandbox += 1 }, flatSection: .todo,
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
        press: NSPoint = NSPoint(x: 100, y: 183), release: NSPoint? = nil,
        sandboxUse: GUISandboxUse? = nil
    ) -> Model {
        let model = Model()
        model.sandboxUse = sandboxUse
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

    /// Through the app's own queue, so `NSApp.currentEvent` is what a real drag makes it.
    @Test(.timeLimit(.minutes(1)))
    func opensOnceWhenThePressSlidesOffAndBack() {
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

        func send(_ type: NSEvent.EventType, y: CGFloat) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 100, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return }
            NSApp.postEvent(event, atStart: true)
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
            guard let next = NSApp.nextEvent(matching: mask, until: Date().addingTimeInterval(1), inMode: .default, dequeue: true)
            else { return }
            window.sendEvent(next)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        for clicks in 1...2 {
            send(.leftMouseDown, y: 183)
            send(.leftMouseDragged, y: 40)
            send(.leftMouseDragged, y: 183)
            send(.leftMouseUp, y: 183)
            #expect(model.opened == clicks)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
        // Released elsewhere, the press must not swallow the next click.
        send(.leftMouseDown, y: 183)
        send(.leftMouseDragged, y: 40)
        send(.leftMouseUp, y: 40)
        send(.leftMouseDown, y: 183)
        send(.leftMouseUp, y: 183)
        #expect(model.opened == 4)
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

    /// The GUI Sandbox display icon opens the Apps tab on release without firing the row press.
    @Test(.timeLimit(.minutes(1)))
    func sandboxIconActsOnReleaseAlone() {
        let use = GUISandboxUse(apps: ["Timer"], isUsers: false)
        // Center of the display icon and its 4pt padded edges in the top flat row.
        for point in [NSPoint(x: 24, y: 179), NSPoint(x: 28, y: 179), NSPoint(x: 32, y: 179)] {
            let clicked = click(press: point, sandboxUse: use)
            #expect(clicked.sandbox == 1)
            #expect(clicked.opened == 0)
        }
        let icon = NSPoint(x: 28, y: 179)
        let abandoned = click(press: icon, release: NSPoint(x: 100, y: 40), sandboxUse: use)
        #expect(abandoned.sandbox == 0)
        #expect(abandoned.opened == 0)
        // Clicking the row beside the icon still opens the row itself.
        let beside = click(press: NSPoint(x: 100, y: 179), sandboxUse: use)
        #expect(beside.opened == 1)
        #expect(beside.sandbox == 0)
    }
}
