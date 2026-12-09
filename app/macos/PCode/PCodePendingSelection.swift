import AppKit
import Combine

/// The sidebar row a click just chose, so the sidebar can move its highlight before the
/// session is shown.
///
/// Showing a session mounts its transcript, composer and inspector in the same view
/// update that moves the highlight, so a slow one left the click with nothing to show
/// for it (and got clicked again). `choose` moves the highlight on its own, lets that
/// reach the screen, then shows the session. It is published apart from the workspace so
/// that first update redraws two rows and nothing else. Main thread only, like the workspace.
final class PCodePendingSelection: ObservableObject {
    /// `PCodeSidebarRow.key` of the chosen row, until its session is shown.
    @Published private(set) var rowKey: String?
    /// Runs its argument once the view updates now pending are on screen.
    private let afterDisplay: (@escaping () -> Void) -> Void
    /// Counts choices, so one overtaken by a later click is dropped unshown.
    private var generation = 0
    /// Whether the latest choice is still waiting for its turn to be shown.
    private var scheduled = false

    init(afterDisplay: @escaping (@escaping () -> Void) -> Void = PCodePendingSelection.afterDisplay) {
        self.afterDisplay = afterDisplay
    }

    /// Highlight `key`'s row now and run `show` after that is displayed. A second click
    /// on a row already on its way does nothing; a click on another row replaces it.
    /// Once `show` has run, a click on a row still highlighted (its session is slow to
    /// open) tries again, so no row is ever left unclickable.
    func choose(_ key: String, then show: @escaping () -> Void) {
        guard !key.isEmpty else { return show() }
        guard rowKey != key || !scheduled else { return }
        rowKey = key
        generation += 1
        scheduled = true
        let chosen = generation
        afterDisplay { [weak self] in
            guard let self, self.generation == chosen else { return }
            self.scheduled = false
            guard self.rowKey == key else { return }
            show()
        }
    }

    /// The selection has caught up (or the choice came to nothing): the highlight follows
    /// the selected session again. With `key`, only if that row is still the pending one.
    func settle(_ key: String? = nil) {
        guard rowKey != nil, key == nil || key == rowKey else { return }
        rowKey = nil
    }

    /// After the run loop's next display pass: SwiftUI and Core Animation commit from
    /// `beforeWaiting` observers, and this one is ordered after them all. The work then
    /// goes to the main queue, so it runs as its own event with its own view update.
    static func afterDisplay(_ work: @escaping () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
        ) { _, _ in
            DispatchQueue.main.async(execute: work)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}
