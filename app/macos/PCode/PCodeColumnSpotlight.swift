import SwiftUI

/// The session on screen being pointed out from elsewhere in the window: by hovering its
/// sidebar row, or a Peek button that would take its place. Its own object, so moving the
/// pointer never republishes the workspace.
@MainActor
final class PCodeColumnSpotlight: ObservableObject {
    enum Reason { case hovered, replacing }

    struct Target: Equatable {
        let paneID: UUID
        let reason: Reason
    }

    /// Long enough that sweeping the pointer down the sidebar doesn't flash the columns.
    static let dwell: TimeInterval = 0.1

    @Published private(set) var target: Target?
    private var requested: Target?
    private var pending: DispatchWorkItem?

    /// Moving between two sessions on screen follows at once; only the first one waits.
    func show(_ paneID: UUID, _ reason: Reason) {
        let next = Target(paneID: paneID, reason: reason)
        guard next != requested else { return }
        pending?.cancel()
        requested = next
        if target != nil { return reveal() }
        let work = DispatchWorkItem { [weak self] in self?.reveal() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dwell, execute: work)
    }

    /// Only the reason that lit a session puts it out: one row's exit can arrive after the
    /// next row's enter.
    func hide(_ paneID: UUID, _ reason: Reason) {
        if requested == Target(paneID: paneID, reason: reason) { clear() }
    }

    func clear(_ reason: Reason) {
        if requested?.reason == reason { clear() }
    }

    /// Finish the dwell now (tests; the timer calls this too).
    func reveal() {
        pending?.cancel()
        pending = nil
        if target != requested { target = requested }
    }

    private func clear() {
        requested = nil
        reveal()
    }
}

/// Drawn over a session's column, whether or not there are others beside it.
struct PCodeColumnSpotlightOverlay: View {
    @ObservedObject var spotlight: PCodeColumnSpotlight
    let paneID: UUID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let target = spotlight.target.flatMap { $0.paneID == paneID ? $0 : nil }
        ZStack {
            if let target {
                let color: Color = target.reason == .replacing ? .orange : .accentColor
                let shape = RoundedRectangle(cornerRadius: PCodeChromeStyle.panelCornerRadius, style: .continuous)
                shape.fill(color.opacity(0.05))
                    .overlay(shape.strokeBorder(color.opacity(0.75), lineWidth: 2))
                    .transition(.opacity)
            }
        }
        .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: target)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
