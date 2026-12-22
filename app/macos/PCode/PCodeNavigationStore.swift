import Combine
import Foundation

/// One window's back and forward history. The window samples its own location and
/// restores one; this holds the stacks and decides which navigation is current.
final class PCodeNavigationStore: ObservableObject {
    @Published var history = PCodeNavigationHistory()
    /// Going back or forward runs ordinary workspace commands, which must not record stops.
    private(set) var replaying = false
    /// Bumped by every navigation, so work a superseded one left pending can tell.
    private(set) var generation = 0

    /// Start a navigation, making anything an earlier one left pending stale.
    @discardableResult
    func supersede() -> Int {
        generation &+= 1
        return generation
    }

    /// Record `location` as the stop being left.
    func leave(_ location: PCodeNavigationLocation?) {
        supersede()
        history.leave(location)
    }

    func move(_ direction: PCodeNavigationHistory.Direction, from current: PCodeNavigationLocation?,
              restore: (PCodeNavigationLocation) -> Bool) {
        replaying = true
        defer { replaying = false }
        // Restoring invokes ordinary workspace commands. Don't hold an inout access to
        // the published stacks while those commands notify observers.
        var history = history
        history.move(direction, from: current, restore: restore)
        self.history = history
    }

    /// Closing the shown pane landed on `paneID`. Not a stop of its own while replaying.
    func didFallBack(to paneID: UUID) {
        if !replaying { history.didFallBack(to: paneID) }
    }
}
