import AppKit

/// Keep an anchor relative to the turn, not a document coordinate: earlier rows may resize.
enum TranscriptPosition: Equatable {
    case bottom
    case turn(String, offset: CGFloat)
    /// Where a session search found its query, unfolded and marked.
    case match(SearchMatch)
}

/// A snapshot of a window, with no strong references to panes, views or file contents.
struct NavigationLocation {
    struct Inspector: Equatable {
        let open: Bool
        let expanded: Bool
        let tab: InspectorTab
        let filter: FileListFilter
        let mode: FileViewerMode
        let diff: String?
        let scope: DiffScope
        let source: String?
        let lines: ClosedRange<Int>?
        let reader: Bool
        let following: Bool

        @MainActor init(_ pane: SessionPane) {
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
            lines = buffer?.historyLines
            reader = pane.filesStore.showsMarkdownReader
            following = state.followAgent
        }

        @MainActor func restore(in pane: SessionPane) {
            let state = pane.inspectorState
            if open { pane.flushDeferredInspectorEvents() }
            state.activeTab = tab
            if state.fileListFilter != filter { state.fileListFilter = filter }
            state.viewerMode = mode
            state.diffScope = scope
            state.focusedFilePath = diff
            if state.followAgent != following { state.followAgent = following }
            if mode == .diff, diff != nil { state.fileScrollToken &+= 1 }
            if let source, mode == .source {
                pane.filesStore.restoreFile(path: source, lines: lines, asReader: reader)
            } else if source == nil {
                pane.filesStore.activeFilePath = nil
            }
            state.isExpanded = expanded
            state.isOpen = open
        }
    }

    struct Conductor: Equatable {
        let profile: UUID
        let scope: ConductorScope
        let project: String?
    }

    let paneID: UUID?
    let sessionID: String?
    let board: String?
    let boardSearch: String
    let conductor: Conductor?
    let inspector: Inspector?
    let position: TranscriptPosition?
    let title: String
    weak var responder: NSView?
    var split: SessionSplit? = nil
}

/// The current location lives in the UI. Sample it only when leaving, so scrolling,
/// typing, background updates and hovering never push entries or truncate Forward.
struct NavigationHistory {
    enum Direction { case back, forward }
    private var back: [NavigationLocation] = []
    private var forward: [NavigationLocation] = []

    mutating func leave(_ location: NavigationLocation?) {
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

    func next(_ direction: Direction, valid: (NavigationLocation) -> Bool) -> NavigationLocation? {
        (direction == .back ? back : forward).last(where: valid)
    }

    /// Only commit the reverse trip if a destination could actually be opened.
    mutating func move(_ direction: Direction, from current: NavigationLocation?,
                       restore: (NavigationLocation) -> Bool) {
        while let candidate = direction == .back ? back.popLast() : forward.popLast() {
            guard restore(candidate) else { continue }
            if let current {
                if direction == .back { forward.append(current) } else { back.append(current) }
            }
            return
        }
    }
}
