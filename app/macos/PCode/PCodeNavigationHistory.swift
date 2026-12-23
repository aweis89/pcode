import AppKit

/// Keep an anchor relative to the turn, not a document coordinate: earlier rows may resize.
enum PCodeTranscriptPosition: Equatable {
    case bottom
    case turn(String, offset: CGFloat)
    /// Where a session search found its query, unfolded and marked.
    case match(PCodeSearchMatch)
}

/// A snapshot of a window, with no strong references to panes, views or file contents.
struct PCodeNavigationLocation {
    struct Inspector: Equatable {
        let open: Bool
        let expanded: Bool
        let tab: PCodeInspectorTab
        let filter: PCodeFileListFilter
        let mode: PCodeFileViewerMode
        let diff: String?
        let scope: PCodeDiffScope
        let source: String?
        let lines: ClosedRange<Int>?

        @MainActor init(_ pane: PCodeSessionPane) {
            let state = pane.inspectorState
            open = state.isOpen
            expanded = state.isExpanded
            tab = state.activeTab
            filter = state.fileListFilter
            mode = state.viewerMode
            diff = state.focusedFilePath
            scope = state.diffScope
            let buffer = pane.filesStore.activeBuffer
            source = buffer?.path
            lines = buffer?.highlightedLineRange ?? buffer?.selectedLineRange
        }

        @MainActor func restore(in pane: PCodeSessionPane) {
            let state = pane.inspectorState
            if open { pane.flushDeferredInspectorEvents() }
            state.activeTab = tab
            if state.fileListFilter != filter { state.fileListFilter = filter }
            state.viewerMode = mode
            state.diffScope = scope
            state.focusedFilePath = diff
            if mode == .diff, diff != nil { state.fileScrollToken &+= 1 }
            if let source, mode == .source {
                pane.filesStore.openFile(path: source, line: lines?.lowerBound, endLine: lines?.upperBound)
            } else if source == nil {
                pane.filesStore.activeFilePath = nil
            }
            state.isExpanded = expanded
            state.isOpen = open
        }
    }

    struct Conductor: Equatable {
        let profile: UUID
        let scope: PCodeConductorScope
        let project: String?
    }

    let paneID: UUID?
    let sessionID: String?
    let board: String?
    let boardSearch: String
    let conductor: Conductor?
    let inspector: Inspector?
    let position: PCodeTranscriptPosition?
    let title: String
    weak var responder: NSView?
    var split: PCodeSessionSplit? = nil
}

/// The current location lives in the UI. Sample it only when leaving, so scrolling,
/// typing, background updates and hovering never push entries or truncate Forward.
struct PCodeNavigationHistory {
    enum Direction { case back, forward }
    private var back: [PCodeNavigationLocation] = []
    private var forward: [PCodeNavigationLocation] = []

    mutating func leave(_ location: PCodeNavigationLocation?) {
        forward.removeAll()
        if let location {
            back.append(location)
            if back.count > 100 { back.removeFirst() }
        }
    }

    /// Closing the active pane can land on the previous session without a Back command.
    /// Consume that one stop, not the earlier file/turn jumps within the same session.
    mutating func didFallBack(to paneID: UUID) {
        if let last = back.last, last.paneID == paneID, last.board == nil, last.conductor == nil {
            back.removeLast()
        }
    }

    func next(_ direction: Direction, valid: (PCodeNavigationLocation) -> Bool) -> PCodeNavigationLocation? {
        (direction == .back ? back : forward).last(where: valid)
    }

    /// Only commit the reverse trip if a destination could actually be opened.
    mutating func move(_ direction: Direction, from current: PCodeNavigationLocation?,
                       restore: (PCodeNavigationLocation) -> Bool) {
        while let candidate = direction == .back ? back.popLast() : forward.popLast() {
            guard restore(candidate) else { continue }
            if let current {
                if direction == .back { forward.append(current) } else { back.append(current) }
            }
            return
        }
    }
}
