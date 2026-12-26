import AppKit
import SwiftUI

/// A list row's click target, which acts as the mouse goes down, like a native source list.
///
/// A plain button acts on release, and only if the same row is still under the pointer. These
/// lists reorder and swap rows by themselves as sessions change state, so a row that moved
/// during the press lost the click. A tap gesture loses more: the click that brings the window
/// forward, and one where the pointer slides a little.
///
/// Buttons inside `label` keep their own clicks. The row draws its own hover and selected
/// states, so pressing changes nothing. Not for rows that can be dragged.
struct OpenOnPressButton<Label: View>: View {
    private let action: () -> Void
    private let label: Label
    /// The press already acted, so its release must not. Never read by `body`.
    @State private var actedOnPress = false
    /// The pointer left the row with the button still down, so coming back is the same press.
    @State private var slidOff = false
    /// When a release acted because its press hadn't been seen.
    @State private var releaseActedAt: TimeInterval = -1
    /// After a stall, press and release arrive together: the release acts, and only then does
    /// SwiftUI report the press. One this soon after is that click, not another.
    private static var lateReport: TimeInterval { 0.1 }

    init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    var body: some View {
        // Still a button's action, for accessibility, which presses it without a mouse, and for a
        // click handled in one go.
        Button {
            if actedOnPress {
                actedOnPress = false
            } else {
                action()
                releaseActedAt = ProcessInfo.processInfo.systemUptime
            }
        } label: { label.contentShape(Rectangle()) }
            .buttonStyle(Style { pressed in
                let dragging = NSApp.currentEvent?.type == .leftMouseDragged
                if pressed {
                    if slidOff, dragging {
                        slidOff = false
                        actedOnPress = true
                        return
                    }
                    slidOff = false
                    guard ProcessInfo.processInfo.systemUptime - releaseActedAt > Self.lateReport else { return }
                    actedOnPress = true
                    action()
                } else {
                    slidOff = dragging
                    // A press released elsewhere never runs the button's action. After this
                    // event, in case it is about to.
                    DispatchQueue.main.async { actedOnPress = false }
                }
            })
    }

    private struct Style: ButtonStyle {
        let onPressChange: (Bool) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .onChange(of: configuration.isPressed) { _, pressed in onPressChange(pressed) }
        }
    }
}
