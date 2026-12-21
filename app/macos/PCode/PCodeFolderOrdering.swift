import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which side of a target folder section a dragged folder would land on.
enum PCodeFolderDropEdge: Equatable {
    case before
    case after
}

/// One remembered position per project, independent of session activity.
enum PCodeFolderOrdering {
    /// App-private UTType for internal sidebar folder drags so Finder `.fileURL` drops
    /// never hit folder drop delegates and other `.data` drop targets never see dragged folders.
    /// Declared in Info.plist by `app/scripts/brand.sh`; an undeclared type never matches a drop.
    static let dragType = UTType(exportedAs: "com.pcode.sidebar-folder")

    static let orderKey = "PCodeWorkspaceFolderOrder"

    /// Both legacy lists can remember the same folder. Wait for restore before
    /// choosing its slot, otherwise every previously active folder wins.
    static func load(in defaults: UserDefaults = .standard, activePaths: Set<String> = []) -> [String] {
        if let saved = defaults.stringArray(forKey: orderKey) { return normalize(saved) }
        let active = normalize(defaults.stringArray(forKey: "PCodeWorkspaceActiveFolderOrder") ?? [])
        let inactive = normalize(defaults.stringArray(forKey: "PCodeWorkspaceInactiveFolderOrder") ?? [])
        let current = (active + inactive).filter(activePaths.contains)
        let migrated = normalize(current + inactive + active)
        defaults.set(migrated, forKey: orderKey)
        return migrated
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

        var result = normalize(order + normalizedVisible)
        result.removeAll { $0 == moving }
        guard let targetIndex = result.firstIndex(of: target) else { return result }
        let insertionIndex = edge == .before ? targetIndex : targetIndex + 1
        result.insert(moving, at: insertionIndex)
        return result
    }

    /// Take the target's visible slot, even when its rows extend offscreen.
    /// Paths are already normalized and scoped to the same reorderable group.
    static func dropEdge(moving: String, target: String, sectionPaths: [String]) -> PCodeFolderDropEdge? {
        guard moving != target,
              let from = sectionPaths.firstIndex(of: moving),
              let to = sectionPaths.firstIndex(of: target) else { return nil }
        return from < to ? .after : .before
    }
}

/// Sidebar-local drag state for reordering project folders. Kept off `PCodeWorkspace`
/// so high-frequency `dropUpdated` hover changes never redraw the detail pane or toolbar.
@MainActor
final class PCodeSidebarFolderDragState: ObservableObject {
    struct DropTarget: Equatable {
        let path: String
        let edge: PCodeFolderDropEdge
    }

    @Published private(set) var dragging: String?
    @Published private(set) var target: DropTarget?

    var onDraggingChanged: ((Bool) -> Void)?
    private var cleanupTimer: Timer?
    private var mouseUpObservedAt: Date?
    private var lastDropActivityAt: Date?

    func begin(path: String) {
        let wasDragging = dragging != nil
        dragging = PCodeWorkspace.normalizePath(path)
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

/// Drop delegate attached to each sidebar folder section for folder reordering.
@MainActor
struct PCodeFolderDropDelegate: DropDelegate {
    let targetPath: String
    let sectionPaths: [String]
    let dragState: PCodeSidebarFolderDragState
    let onMove: (String, String, PCodeFolderDropEdge) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        dragState.dragging != nil && info.hasItemsConforming(to: [PCodeFolderOrdering.dragType])
    }

    private var dropEdge: PCodeFolderDropEdge? {
        guard let dragged = dragState.dragging else { return nil }
        return PCodeFolderOrdering.dropEdge(
            moving: dragged, target: targetPath, sectionPaths: sectionPaths)
    }

    func dropEntered(info: DropInfo) {
        _ = updateIndicator()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: updateIndicator() ? .move : .cancel)
    }

    func dropExited(info: DropInfo) {
        dragState.clearTarget(for: targetPath)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { dragState.end() }
        guard let dragged = dragState.dragging, let edge = dropEdge else { return false }
        return onMove(dragged, targetPath, edge)
    }

    private func updateIndicator() -> Bool {
        dragState.noteDropActivity()
        guard let edge = dropEdge else {
            dragState.clearTarget(for: targetPath)
            return false
        }
        dragState.updateTarget(path: targetPath, edge: edge)
        return true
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
