import Combine
import Foundation

/// Keeps one build of `PCodeWorkspace.projectGroups` until something it reads may
/// have changed.
///
/// One SwiftUI update pass reads `projectGroups` from the sidebar, Conductor, the
/// board and more, and each read used to regroup and re-sort every session. The
/// inputs are spread over the workspace's published properties, a few private
/// dictionaries, and every open pane's own published state (activity, host status,
/// blank/draft, session ID). Invalidation is deliberately conservative, so the
/// sidebar is never staler than it would be without the cache:
///
/// - the workspace's `objectWillChange` (every `@Published` input, plus the explicit
///   sends that follow changes to unpublished state),
/// - each open pane's `objectWillChange` and its browser store's (paused tabs read as
///   waiting), see `observe(panes:)`,
/// - an explicit `invalidate()` from the workspace's unpublished inputs,
/// - and the end of the current main run-loop turn, so an input nobody announces can
///   at worst go unseen for the rest of the turn it changed in.
///
/// That expiry is a backstop, not a redraw: SwiftUI can render from a build made earlier
/// in the same turn. Any new input must announce itself through one of the first three.
///
/// Main thread only; `PCodeWorkspace.projectGroups` builds afresh off the main thread.
final class PCodeProjectGroupsCache {
    private var groups: [PCodeProjectGroup]?
    private var ownerSubscription: AnyCancellable?
    private var extraSubscriptions: [AnyCancellable] = []
    private var paneSubscriptions: [UUID: AnyCancellable] = [:]
    private var expiryScheduled = false
    /// How many times `groups(_:)` has called its builder (tests).
    private(set) var buildCount = 0

    /// The cached groups, or `build()`'s result, kept until the next invalidation.
    func groups(_ build: () -> [PCodeProjectGroup]) -> [PCodeProjectGroup] {
        if let groups { return groups }
        let built = build()
        buildCount += 1
        groups = built
        scheduleTurnExpiry()
        return built
    }

    func invalidate() {
        groups = nil
    }

    /// Invalidate whenever `publisher` (the workspace's `objectWillChange`) fires.
    func observe(_ publisher: ObservableObjectPublisher) {
        ownerSubscription = publisher.sink { [weak self] _ in self?.invalidateOnMain() }
    }

    /// Invalidate whenever an additional publisher (e.g. `PCodeProfileStore.shared.$config`) emits.
    func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
        extraSubscriptions.append(
            publisher.sink { [weak self] _ in self?.invalidateOnMain() }
        )
    }

    /// Invalidate whenever one of `panes` (or its browser store) announces a change.
    /// Call with the full pane list each time it changes; panes no longer listed are dropped.
    func observe(panes: [PCodeSessionPane]) {
        var next: [UUID: AnyCancellable] = [:]
        next.reserveCapacity(panes.count)
        for pane in panes {
            if let existing = paneSubscriptions.removeValue(forKey: pane.id) {
                next[pane.id] = existing
                continue
            }
            next[pane.id] = Publishers.Merge(pane.objectWillChange, pane.browserStore.objectWillChange)
                .sink { [weak self] _ in self?.invalidateOnMain() }
        }
        paneSubscriptions = next
        invalidate()
    }

    private func invalidateOnMain() {
        if Thread.isMainThread {
            invalidate()
        } else {
            DispatchQueue.main.async { [weak self] in self?.invalidate() }
        }
    }

    /// Drop the build once the main queue next drains, so it never outlives the
    /// run-loop turn that built it.
    private func scheduleTurnExpiry() {
        guard !expiryScheduled else { return }
        expiryScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.expiryScheduled = false
            self.invalidate()
        }
    }
}
