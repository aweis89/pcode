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
    struct ReconcileResult: Equatable {
        let activeOrder: [String]
        let inactiveOrder: [String]
        let currentActive: Set<String>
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

        return ReconcileResult(
            activeOrder: nextActive,
            inactiveOrder: nextInactive,
            currentActive: Set(normalizedActive)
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

    func begin(path: String, isActive: Bool) {
        let normalized = PCodeWorkspace.normalizePath(path)
        let next = DraggedFolder(path: normalized, isActive: isActive)
        let wasDragging = dragging != nil
        dragging = next
        target = nil
        mouseUpObservedAt = nil
        if !wasDragging { onDraggingChanged?(true) }
        startCleanupTimer()
    }

    func updateTarget(path: String, edge: PCodeFolderDropEdge) {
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
        if wasDragging { onDraggingChanged?(false) }
    }

    private func startCleanupTimer() {
        stopCleanupTimer()
        // SwiftUI `.onDrag` provides no cancel callback when a drag ends outside the window
        // or via Escape. Once the primary button has stayed released past the drop window,
        // clear any leftover drag state automatically.
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.dragging != nil else { return }
                let leftButtonDown = (NSEvent.pressedMouseButtons & 1) != 0
                if leftButtonDown {
                    self.mouseUpObservedAt = nil
                } else if let since = self.mouseUpObservedAt {
                    if Date().timeIntervalSince(since) >= 0.25 {
                        self.end()
                    }
                } else {
                    self.mouseUpObservedAt = Date()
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
        // so Finder `.fileURL` drops pass straight through to the sidebar's folder-add drop handler.
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            return false
        }
        return info.hasItemsConforming(to: [.data])
    }

    func dropEntered(info: DropInfo) {
        updateIndicator(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            dragState.clearTarget(for: targetPath)
            return DropProposal(operation: .forbidden)
        }
        updateIndicator(for: info)
        return DropProposal(operation: .move)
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
        let moved = onMove(dragged.path, targetPath, edge, targetIsActive)
        dragState.end()
        return moved
    }

    private func updateIndicator(for info: DropInfo) {
        guard let dragged = dragState.dragging,
              dragged.isActive == targetIsActive else {
            dragState.clearTarget(for: targetPath)
            return
        }
        let edge = PCodeFolderOrdering.dropEdge(locationY: info.location.y, sectionHeight: sectionHeight)
        if PCodeFolderOrdering.wouldChangeVisibleOrder(
            moving: dragged.path,
            target: targetPath,
            edge: edge,
            visiblePaths: sectionPaths
        ) {
            dragState.updateTarget(path: targetPath, edge: edge)
        } else {
            dragState.clearTarget(for: targetPath)
        }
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
