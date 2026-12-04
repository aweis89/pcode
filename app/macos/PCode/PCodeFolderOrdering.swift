import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which side of a target folder section a dragged folder would land on.
enum PCodeFolderDropEdge: Equatable {
    case before
    case after
}

/// Pure, persisted ordering logic for sidebar project folders.
///
/// Active (live) projects always appear above inactive (non-live) projects, while
/// each section maintains its own stable order so switching panes, hibernating/waking,
/// starting new sessions, or receiving messages never reshuffles projects back and forth.
/// Users can drag folders to reorder them within either section.
enum PCodeFolderOrdering {
    /// App-private UTType for internal sidebar folder drags so Finder `.fileURL` drops
    /// never hit folder drop delegates and dragged folders never vend generic `public.data`.
    static let dragType = UTType(importedAs: "com.pcode.sidebar-folder")

    struct ReconcileResult: Equatable {
        let activeOrder: [String]
        let inactiveOrder: [String]
        /// Folders that are currently active, plus any previously active folders not yet
        /// recorded in `inactiveOrder` (e.g. a newly created session whose pane closed
        /// before `reloadHistory()` finished writing it into `history`).
        let trackedActive: Set<String>
    }

    /// Normalize paths and deduplicate while preserving first occurrence.
    static func normalize(_ paths: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for raw in paths {
            let path = PCodeWorkspace.normalizePath(raw)
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            result.append(path)
        }
        return result
    }

    /// Order `candidates` by their saved positions in `savedOrder`, appending any
    /// unseen candidates at the end in their discovery order.
    static func orderedPaths(candidates: [String], savedOrder: [String]) -> [String] {
        let normalizedCandidates = normalize(candidates)
        let candidateSet = Set(normalizedCandidates)
        var result: [String] = []
        var seen: Set<String> = []
        for raw in savedOrder {
            let path = PCodeWorkspace.normalizePath(raw)
            guard candidateSet.contains(path), seen.insert(path).inserted else { continue }
            result.append(path)
        }
        for path in normalizedCandidates where seen.insert(path).inserted {
            result.append(path)
        }
        return result
    }

    /// Record any newly seen active or inactive folders into their section's persisted
    /// order without disturbing folders whose positions are already known.
    ///
    /// - Newly active folders not yet in `activeOrder` append at the end of `activeOrder`
    ///   (right above the active/inactive boundary) so existing active folders do not shift.
    /// - Folders that just transitioned from active to inactive and have never had a saved
    ///   slot in `inactiveOrder` insert at the top of `inactiveOrder` (right below the
    ///   boundary, preserving their relative active order) instead of disappearing to the
    ///   bottom of old history.
    /// - Newly discovered inactive folders (e.g. initial seed or fresh disk history) append
    ///   at the end of `inactiveOrder` in their discovery order.
    static func reconcile(
        activeCandidates: [String],
        inactiveCandidates: [String],
        activeOrder: [String],
        inactiveOrder: [String],
        previouslyActive: Set<String>
    ) -> ReconcileResult {
        let normalizedActive = normalize(activeCandidates)
        let normalizedInactive = normalize(inactiveCandidates)

        var nextActive = normalize(activeOrder)
        var activeSeen = Set(nextActive)
        for path in normalizedActive where activeSeen.insert(path).inserted {
            nextActive.append(path)
        }

        var nextInactive = normalize(inactiveOrder)
        var inactiveSeen = Set(nextInactive)
        let activeIndex = Dictionary(uniqueKeysWithValues: nextActive.enumerated().map { ($1, $0) })

        var newlyDeactivated: [String] = []
        var newlyDiscovered: [String] = []
        for path in normalizedInactive where inactiveSeen.insert(path).inserted {
            if previouslyActive.contains(path) {
                newlyDeactivated.append(path)
            } else {
                newlyDiscovered.append(path)
            }
        }
        if !newlyDeactivated.isEmpty {
            newlyDeactivated.sort { lhs, rhs in
                (activeIndex[lhs] ?? .max) < (activeIndex[rhs] ?? .max)
            }
            nextInactive.insert(contentsOf: newlyDeactivated, at: 0)
        }
        if !newlyDiscovered.isEmpty {
            nextInactive.append(contentsOf: newlyDiscovered)
        }

        // Preserve previously-active folders that have not yet shown up in `inactiveOrder`
        // (for instance, closing a brand-new session before `reloadHistory()` lands), so
        // when they do appear in `inactiveCandidates` they still land at the top of Inactive.
        let currentActiveSet = Set(normalizedActive)
        let pendingDeactivated = previouslyActive.filter { !currentActiveSet.contains($0) && !inactiveSeen.contains($0) }

        return ReconcileResult(
            activeOrder: nextActive,
            inactiveOrder: nextInactive,
            trackedActive: currentActiveSet.union(pendingDeactivated)
        )
    }

    /// Whether dropping `moving` before/after `target` would actually change `visiblePaths`.
    static func wouldChangeVisibleOrder(
        moving: String,
        target: String,
        edge: PCodeFolderDropEdge,
        visiblePaths: [String]
    ) -> Bool {
        let normalizedMoving = PCodeWorkspace.normalizePath(moving)
        let normalizedTarget = PCodeWorkspace.normalizePath(target)
        guard normalizedMoving != normalizedTarget else { return false }
        let normalizedVisible = normalize(visiblePaths)
        guard let fromIndex = normalizedVisible.firstIndex(of: normalizedMoving),
              let targetIndex = normalizedVisible.firstIndex(of: normalizedTarget) else {
            return false
        }
        switch edge {
        case .before:
            return fromIndex != targetIndex - 1
        case .after:
            return fromIndex != targetIndex + 1
        }
    }

    /// Move `movingPath` before or after `targetPath` in `order`, preserving the relative
    /// positions of any remembered folders that are not currently visible.
    static func move(
        _ movingPath: String,
        relativeTo targetPath: String,
        edge: PCodeFolderDropEdge,
        in order: [String],
        visiblePaths: [String]
    ) -> [String] {
        let moving = PCodeWorkspace.normalizePath(movingPath)
        let target = PCodeWorkspace.normalizePath(targetPath)
        let normalizedVisible = normalize(visiblePaths)
        guard wouldChangeVisibleOrder(
            moving: moving,
            target: target,
            edge: edge,
            visiblePaths: normalizedVisible
        ) else {
            return normalize(order)
        }

        var result = normalize(order)
        var seen = Set(result)
        for path in normalizedVisible where seen.insert(path).inserted {
            result.append(path)
        }

        result.removeAll { $0 == moving }
        guard let targetIndex = result.firstIndex(of: target) else { return result }
        let insertionIndex = edge == .before ? targetIndex : targetIndex + 1
        result.insert(moving, at: insertionIndex)
        return result
    }

    /// Top half of a folder section targets `.before`; bottom half targets `.after`.
    static func dropEdge(locationY: CGFloat, sectionHeight: CGFloat) -> PCodeFolderDropEdge {
        guard sectionHeight > 0 else { return .before }
        return locationY < sectionHeight / 2 ? .before : .after
    }
}

/// Pure layout of the sidebar's inactive folders: below active folders they fold behind
/// one `Inactive · N` line, and when shown they're grouped by profile tag.
enum PCodeInactiveFolders {
    static let expandedKey = "PCodeWorkspaceInactiveFoldersExpanded"

    /// Whether the user unfolded the inactive folders; folded until they do.
    static func isExpanded(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: expandedKey)
    }

    static func setExpanded(_ expanded: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(expanded, forKey: expandedKey)
    }

    /// Folders sharing a profile tag (`nil`: no tag), in sidebar order.
    struct TagGroup: Equatable {
        let tag: String?
        let paths: [String]
    }

    /// Untagged folders first, then one group per tag sorted by name; each group keeps
    /// the folders' relative order from `paths`.
    static func grouped(_ paths: [String], tag: (String) -> String?) -> [TagGroup] {
        var untagged: [String] = []
        var byTag: [String: [String]] = [:]
        for path in paths {
            if let name = tag(path), !name.isEmpty {
                byTag[name, default: []].append(path)
            } else {
                untagged.append(path)
            }
        }
        var groups: [TagGroup] = untagged.isEmpty ? [] : [TagGroup(tag: nil, paths: untagged)]
        let tags = byTag.keys.sorted { lhs, rhs in
            let order = lhs.localizedCaseInsensitiveCompare(rhs)
            return order == .orderedSame ? lhs < rhs : order == .orderedAscending
        }
        for name in tags {
            groups.append(TagGroup(tag: name, paths: byTag[name] ?? []))
        }
        return groups
    }

    /// The `Inactive · N` line only makes sense under active folders; with none, the
    /// inactive folders are the whole list and show directly.
    static func isCollapsible(activeCount: Int, inactiveCount: Int) -> Bool {
        activeCount > 0 && inactiveCount > 0
    }

    /// The inactive folders to draw: all of them unless the section is collapsed, and then
    /// only the `pinned` ones (the selected session's folder), so what the user is looking
    /// at never disappears behind the fold.
    static func visiblePaths(
        _ paths: [String],
        collapsible: Bool,
        expanded: Bool,
        pinned: Set<String>
    ) -> [String] {
        guard collapsible, !expanded else { return paths }
        return paths.filter(pinned.contains)
    }
}

/// Sidebar-local drag state for reordering project folders. Kept off `PCodeWorkspace`
/// so high-frequency `dropUpdated` hover changes never redraw the detail pane or toolbar.
@MainActor
final class PCodeSidebarFolderDragState: ObservableObject {
    struct DraggedFolder: Equatable {
        let path: String
        let isActive: Bool
    }

    struct DropTarget: Equatable {
        let path: String
        let edge: PCodeFolderDropEdge
    }

    @Published private(set) var dragging: DraggedFolder?
    @Published private(set) var target: DropTarget?

    var onDraggingChanged: ((Bool) -> Void)?
    private var cleanupTimer: Timer?
    private var mouseUpObservedAt: Date?
    private var lastDropActivityAt: Date?

    func begin(path: String, isActive: Bool) {
        let normalized = PCodeWorkspace.normalizePath(path)
        let next = DraggedFolder(path: normalized, isActive: isActive)
        let wasDragging = dragging != nil
        dragging = next
        target = nil
        mouseUpObservedAt = nil
        lastDropActivityAt = Date()
        if !wasDragging { onDraggingChanged?(true) }
        startCleanupTimer()
    }

    func noteDropActivity() {
        lastDropActivityAt = Date()
    }

    func updateTarget(path: String, edge: PCodeFolderDropEdge) {
        noteDropActivity()
        let next = DropTarget(path: path, edge: edge)
        if target != next { target = next }
    }

    func clearTarget(for path: String) {
        if target?.path == path { target = nil }
    }

    func end() {
        stopCleanupTimer()
        let wasDragging = dragging != nil
        if target != nil { target = nil }
        if dragging != nil { dragging = nil }
        mouseUpObservedAt = nil
        lastDropActivityAt = nil
        if wasDragging { onDraggingChanged?(false) }
    }

    private func startCleanupTimer() {
        stopCleanupTimer()
        // SwiftUI `.onDrag` provides no cancel callback when a drag ends outside the window
        // or via Escape. Clear lingering drag state once the primary button has been released
        // AND no drop-delegate updates have arrived recently (protecting Trackpad Drag Lock
        // and Three-Finger Drag repositioning where `pressedMouseButtons` can briefly be 0).
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.dragging != nil else { return }
                let now = Date()
                let leftButtonDown = (NSEvent.pressedMouseButtons & 1) != 0
                let recentDropActivity = self.lastDropActivityAt.map { now.timeIntervalSince($0) < 0.35 } ?? false
                if leftButtonDown || recentDropActivity {
                    self.mouseUpObservedAt = nil
                } else if let since = self.mouseUpObservedAt {
                    if now.timeIntervalSince(since) >= 0.25 {
                        self.end()
                    }
                } else {
                    self.mouseUpObservedAt = now
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cleanupTimer = timer
    }

    private func stopCleanupTimer() {
        cleanupTimer?.invalidate()
        cleanupTimer = nil
    }

    deinit {
        cleanupTimer?.invalidate()
    }
}

/// Drop delegate attached to each sidebar folder section for same-section folder reordering.
@MainActor
struct PCodeFolderDropDelegate: DropDelegate {
    let targetPath: String
    let targetIsActive: Bool
    let sectionPaths: [String]
    let sectionHeight: CGFloat
    let dragState: PCodeSidebarFolderDragState
    let onMove: (String, String, PCodeFolderDropEdge, Bool) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        // Only accept internal sidebar folder drags within the same section (live or non-live),
        // so Finder `.fileURL` drops never match this delegate.
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            return false
        }
        return info.hasItemsConforming(to: [PCodeFolderOrdering.dragType])
    }

    func dropEntered(info: DropInfo) {
        dragState.noteDropActivity()
        _ = updateIndicator(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        dragState.noteDropActivity()
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            dragState.clearTarget(for: targetPath)
            return DropProposal(operation: .forbidden)
        }
        let wouldMove = updateIndicator(for: info)
        return DropProposal(operation: wouldMove ? .move : .cancel)
    }

    func dropExited(info: DropInfo) {
        dragState.clearTarget(for: targetPath)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            dragState.end()
            return false
        }
        let edge = PCodeFolderOrdering.dropEdge(locationY: info.location.y, sectionHeight: sectionHeight)
        // `sectionPaths` can be narrower than the section (one tag group of Inactive):
        // a drop outside it is no reorder.
        guard PCodeFolderOrdering.wouldChangeVisibleOrder(
            moving: dragged.path, target: targetPath, edge: edge, visiblePaths: sectionPaths)
        else {
            dragState.end()
            return false
        }
        let moved = onMove(dragged.path, targetPath, edge, targetIsActive)
        dragState.end()
        return moved
    }

    @discardableResult
    private func updateIndicator(for info: DropInfo) -> Bool {
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            dragState.clearTarget(for: targetPath)
            return false
        }
        let edge = PCodeFolderOrdering.dropEdge(locationY: info.location.y, sectionHeight: sectionHeight)
        let wouldMove = PCodeFolderOrdering.wouldChangeVisibleOrder(
            moving: dragged.path,
            target: targetPath,
            edge: edge,
            visiblePaths: sectionPaths
        )
        if wouldMove {
            dragState.updateTarget(path: targetPath, edge: edge)
        } else {
            dragState.clearTarget(for: targetPath)
        }
        return wouldMove
    }
}

/// Crisp insertion bar rendered at the top or bottom edge of the target folder section.
struct PCodeFolderDropIndicator: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
        }
        .padding(.horizontal, 4)
        .allowsHitTesting(false)
    }
}
