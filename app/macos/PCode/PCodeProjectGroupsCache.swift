import Combine
import Foundation

/// Keeps one build of `PCodeSidebarStore.projectGroups` until something it reads may
/// have changed.
///
/// Shared resource publications, the two local ordering preferences, profile
/// changes and pane/browser publications invalidate immediately. Window chrome,
/// selection and unrelated presentation state aren't grouping inputs. The first
/// read each turn checks the few pane inputs that can change without publishing
/// (notably a background browser tab pausing) rather than sorting history again.
///
/// Main thread only; `PCodeSidebarStore.projectGroups` builds afresh off the main thread.
final class PCodeProjectGroupsCache {
    private var groups: [PCodeProjectGroup]?
    private var ownerSubscription: AnyCancellable?
    private var extraSubscriptions: [AnyCancellable] = []
    private var paneSubscriptions: [UUID: AnyCancellable] = [:]
    struct PaneInput: Equatable {
        let pane: ObjectIdentifier
        let started: Date
        let browserWaiting: Bool
    }
    private var inputs: [PaneInput] = []
    private var validatedThisTurn = false
    private var invalidationScheduled = false
    /// How many times `groups(_:)` has called its builder (tests).
    private(set) var buildCount = 0

    /// The cached groups, or `build()`'s result, kept until the next invalidation.
    func groups(
        paneInputs: () -> [PaneInput] = { [] },
        _ build: () -> [PCodeProjectGroup]
    ) -> [PCodeProjectGroup] {
        if !validatedThisTurn {
            let current = paneInputs()
            if current != inputs { groups = nil }
            inputs = current
            validatedThisTurn = true
            DispatchQueue.main.async { [weak self] in self?.validatedThisTurn = false }
        }
        if let groups { return groups }
        let built = build()
        buildCount += 1
        groups = built
        return built
    }

    func invalidate() {
        groups = nil
    }

    /// Invalidate whenever `publisher` (the shared resources' `objectWillChange`) fires.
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
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.invalidate() }
            return
        }
        invalidate()
        // Combine publishes before storage changes. Don't retain a build made
        // by another synchronous subscriber reading the old value indefinitely.
        guard !invalidationScheduled else { return }
        invalidationScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.invalidationScheduled = false
            self?.invalidate()
        }
    }
}
