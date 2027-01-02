import AppKit
import SwiftUI

// The Changes card's hover: resting on a file shows its diff in a second card beside the
// list. Clicking the file still opens it in the Inspector.

/// Where the diff goes beside the list it belongs to, in AppKit's y-up screen coordinates.
enum ChangedFilePlacement {
    enum Side: Equatable { case right, left, below, above }

    /// Room for about 60 columns: the right side is taken without looking further.
    static let comfortableWidth: CGFloat = 560
    /// Narrower than this beside the list, the diff goes under or over it instead.
    static let minimumWidth: CGFloat = 340
    /// With less room than this (a small window), a diff would be a strip: none is shown.
    static let minimumHeight: CGFloat = 120
    static let gap = FloatingCard.gap

    static func side(list: CGRect, bounds: CGRect) -> Side {
        let right = bounds.maxX - list.maxX - gap
        let left = list.minX - gap - bounds.minX
        if right >= comfortableWidth || (right >= left && right >= minimumWidth) { return .right }
        if left >= minimumWidth { return .left }
        return list.minY - bounds.minY >= bounds.maxY - list.maxY ? .below : .above
    }

    /// The most room a diff can take on `side` without covering the list, or growing up past
    /// its top when beside it.
    static func room(on side: Side, list: CGRect, bounds: CGRect) -> CGSize {
        switch side {
        case .right: CGSize(width: bounds.maxX - list.maxX - gap, height: list.maxY - bounds.minY)
        case .left: CGSize(width: list.minX - gap - bounds.minX, height: list.maxY - bounds.minY)
        case .below: CGSize(width: bounds.width, height: list.minY - gap - bounds.minY)
        case .above: CGSize(width: bounds.width, height: bounds.maxY - list.maxY - gap)
        }
    }

    /// Level with the list's top, not the row's, so the diffs of one file after another
    /// appear in one place. The edge nearest the list never moves.
    static func frame(size: CGSize, side: Side, list: CGRect, bounds: CGRect) -> CGRect {
        let origin: CGPoint = switch side {
        case .right: CGPoint(x: list.maxX + gap, y: max(bounds.minY, list.maxY - size.height))
        case .left: CGPoint(x: list.minX - gap - size.width, y: max(bounds.minY, list.maxY - size.height))
        case .below: CGPoint(x: max(bounds.minX, min(list.minX, bounds.maxX - size.width)), y: list.minY - gap - size.height)
        case .above: CGPoint(x: max(bounds.minX, min(list.minX, bounds.maxX - size.width)), y: list.maxY + gap)
        }
        return CGRect(origin: origin, size: size)
    }

    /// Whether going from `start` to `point` is on the way to the diff: inside the triangle
    /// from `start` to the diff's nearest edge, as a menu decides about its submenu.
    static func isHeading(from start: CGPoint, to point: CGPoint, card: CGRect, side: Side) -> Bool {
        let (a, b): (CGPoint, CGPoint) = switch side {
        case .right: (CGPoint(x: card.minX, y: card.minY), CGPoint(x: card.minX, y: card.maxY))
        case .left: (CGPoint(x: card.maxX, y: card.minY), CGPoint(x: card.maxX, y: card.maxY))
        case .below: (CGPoint(x: card.minX, y: card.maxY), CGPoint(x: card.maxX, y: card.maxY))
        case .above: (CGPoint(x: card.minX, y: card.minY), CGPoint(x: card.maxX, y: card.minY))
        }
        func turn(_ p: CGPoint, _ q: CGPoint) -> CGFloat {
            (q.x - p.x) * (point.y - p.y) - (q.y - p.y) * (point.x - p.x)
        }
        let turns = [turn(start, a), turn(a, b), turn(b, start)]
        return point != start && (turns.allSatisfy { $0 >= 0 } || turns.allSatisfy { $0 <= 0 })
    }
}

/// When a file's diff shows, changes to another's, and goes. Fed the row under the pointer and
/// the pointer's position; owns no window, so it is tested with plain values.
struct ChangedFileHover {
    /// Before the first diff, as the transcript's rows wait.
    static let dwell: TimeInterval = 0.38
    /// Before another file's diff takes its place.
    static let switchDwell: TimeInterval = 0.15
    /// Before the diff goes once the pointer is off its row, the other rows and the diff.
    static let closeGrace: TimeInterval = 0.18
    /// How long a pointer heading for the diff can cross other rows, and how long it can
    /// pause on the way.
    static let longestTrip: TimeInterval = 0.8
    static let longestPause: TimeInterval = 0.1

    enum Step: Equatable { case none, show(String), hide }

    private(set) var hovered: String?
    private(set) var shown: String?
    private var hoveredAt: TimeInterval = 0
    /// Where and when the pointer was last on the shown file's row.
    private var start: CGPoint?
    private var startedAt: TimeInterval = 0
    private var last = CGPoint.zero
    private var movedAt: TimeInterval = 0
    private var leftAt: TimeInterval?

    var isIdle: Bool { hovered == nil && shown == nil }

    mutating func enter(_ id: String, now: TimeInterval) {
        guard hovered != id else { return }
        hovered = id
        hoveredAt = now
    }

    /// Rows report leaving after the next one reports entering, or before.
    mutating func exit(_ id: String) {
        if hovered == id { hovered = nil }
    }

    mutating func reset() { self = Self() }

    /// The rows moved under the pointer: whichever it is on now waits its dwell again.
    mutating func restart(now: TimeInterval) {
        didHide()
        hoveredAt = now
    }

    /// `card` is the diff's frame while one shows. The caller shows a `.show` file if it has
    /// its diff and says so with `didShow`; until then it is asked again.
    mutating func tick(
        at point: CGPoint, now: TimeInterval, card: CGRect?, side: ChangedFilePlacement.Side
    ) -> Step {
        if point != last {
            last = point
            movedAt = now
        }
        guard let shown, let card else {
            guard let hovered, now - hoveredAt >= Self.dwell else { return .none }
            return .show(hovered)
        }
        // Grown by the gap to the list, so there is no dead strip to cross.
        let reach = ChangedFilePlacement.gap + 1
        if card.insetBy(dx: -reach, dy: -reach).contains(point) {
            leftAt = nil
            hoveredAt = now
            // Leaving the diff isn't on the way to it, wherever the trip there began.
            start = nil
            return .none
        }
        if hovered == shown {
            leftAt = nil
            start = point
            startedAt = now
            return .none
        }
        if let start, now - startedAt < Self.longestTrip, now - movedAt < Self.longestPause,
           ChangedFilePlacement.isHeading(from: start, to: point, card: card, side: side)
        {
            leftAt = nil
            hoveredAt = now
            return .none
        }
        if let hovered {
            leftAt = nil
            return now - hoveredAt >= Self.switchDwell ? .show(hovered) : .none
        }
        guard let left = leftAt else {
            leftAt = now
            return .none
        }
        return now - left >= Self.closeGrace ? .hide : .none
    }

    mutating func didShow(_ id: String) {
        shown = id
        leftAt = nil
        start = nil
    }

    mutating func didHide() {
        shown = nil
        leftAt = nil
        start = nil
    }
}

/// Shows the diff of the file the pointer rests on, beside the Changes card.
@MainActor
final class ChangedFilePeek: ObservableObject {
    /// The file whose diff shows, else the one under the pointer: its row is marked, so the
    /// diff says which file it is of.
    @Published private(set) var markedID: String?
    /// The file under the pointer, else the one whose diff shows. Its row has the buttons, so
    /// they are there to click before the diff has caught up.
    @Published private(set) var activeID: String?

    /// In the list, to find its window.
    weak var anchor: NSView?
    private var hover = ChangedFileHover()
    private var files: [String: SessionResults.ChangedFile] = [:]
    private var diff: ((SessionResults.ChangedFile) -> FileDiff?)?
    private var theme: TranscriptTheme?
    private var reference: ((LineReference, LineSnippet?) -> Void)?
    private var timer: Timer?
    /// The list as the diff was placed beside it, and how far its rows were from its top.
    private var listFrame = CGRect.zero
    private var rowsOffset: CGFloat = 0
    private var shownDiff: FileDiff?
    private var refreshedAt: TimeInterval = 0
    /// How often a diff on screen is looked up again: its file can be edited, or its patch read
    /// from Git, meanwhile.
    static let refreshInterval: TimeInterval = 0.5
    private(set) var panel: ChangedFilePanel?
    private var side = ChangedFilePlacement.Side.right
    /// Replaced in tests.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }

    deinit {
        let timer = timer, panel = panel
        let teardown = {
            timer?.invalidate()
            if let panel {
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { teardown() }
        } else {
            DispatchQueue.main.async { teardown() }
        }
    }

    /// The pointer came onto a file's row, or left it.
    func hoverChanged(
        _ inside: Bool, file: SessionResults.ChangedFile, theme: TranscriptTheme,
        diff: @escaping (SessionResults.ChangedFile) -> FileDiff?,
        reference: ((LineReference, LineSnippet?) -> Void)? = nil
    ) {
        if inside {
            files[file.id] = file
            self.theme = theme
            self.diff = diff
            self.reference = reference
            hover.enter(file.id, now: ProcessInfo.processInfo.systemUptime)
            watch()
        } else {
            hover.exit(file.id)
        }
        mark()
    }

    /// The files listed now. A row that goes away under the pointer doesn't report it leaving.
    func filesChanged(_ listed: [SessionResults.ChangedFile]) {
        let ids = Set(listed.map(\.id))
        for file in listed where files[file.id] != nil { files[file.id] = file }
        if let hovered = hover.hovered, !ids.contains(hovered) { hover.exit(hovered) }
        if let shown = hover.shown, !ids.contains(shown) {
            hidePanel(animated: true)
            hover.didHide()
        }
        mark()
    }

    /// Take the diff down at once: the list closed, or a file was opened.
    func close(animated: Bool = false) {
        hover.reset()
        hidePanel(animated: animated)
        stopWatching()
        mark()
    }

    private func mark() {
        let id = hover.shown ?? hover.hovered
        if markedID != id { markedID = id }
        let active = hover.hovered ?? hover.shown
        if activeID != active { activeID = active }
    }

    /// Polled while the pointer is on a row or a diff shows: the pointer crosses two windows,
    /// and no tracking area sees all of its way.
    private func watch() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopWatching() {
        timer?.invalidate()
        timer = nil
    }

    /// Not private so tests can move the pointer and the clock.
    func tick(now: TimeInterval) {
        guard let anchor, let list = anchor.window as? FloatingPanel, list.isVisible, !list.ignoresMouseEvents else {
            close()
            return
        }
        if hover.shown != nil {
            if abs(Self.rowsOffset(of: anchor, in: list) - rowsOffset) > 0.5 {
                hidePanel(animated: true)
                hover.restart(now: now)
            } else {
                refresh(beside: list, now: now)
            }
        }
        // Lines are picked in it: it stays, wherever the pointer goes.
        if hover.shown != nil, panel?.peek.selection != nil { return }
        switch hover.tick(at: pointerLocation(), now: now, card: panel?.shownFrame, side: side) {
        case .none:
            break
        case .show(let id):
            if let file = files[id], let place = place(beside: list), let diff = diff?(file), show(diff, at: place, over: list) {
                refreshedAt = now
                hover.didShow(id)
            } else if hover.shown != nil {
                // Nothing to show for this one (or not read yet): don't leave another file's up.
                hidePanel(animated: true)
                hover.didHide()
            }
        case .hide:
            hidePanel(animated: true)
            hover.didHide()
        }
        mark()
        if hover.isIdle { stopWatching() }
    }

    /// How far the rows are from the top of their window: it changes when they scroll, not
    /// when the window moves or grows.
    private static func rowsOffset(of anchor: NSView, in window: NSWindow) -> CGFloat {
        window.frame.height - anchor.convert(anchor.bounds, to: nil).maxY
    }

    /// Keep the diff on screen that of its file as it is now, and beside the list.
    private func refresh(beside list: FloatingPanel, now: TimeInterval) {
        var latest = shownDiff
        if now - refreshedAt >= Self.refreshInterval, let id = hover.shown, let file = files[id] {
            refreshedAt = now
            latest = diff?(file) ?? shownDiff
        }
        guard let latest, latest != shownDiff || list.frame != listFrame else { return }
        guard let place = place(beside: list), show(latest, at: place, over: list, isUpdate: true) else {
            hidePanel(animated: true)
            hover.didHide()
            return
        }
    }

    private struct Place {
        let side: ChangedFilePlacement.Side
        let list: CGRect
        let bounds: CGRect
        let room: CGSize
    }

    /// Where a diff goes now, on the side it is already on if one shows and still fits. Nil
    /// without the room.
    private func place(beside list: FloatingPanel) -> Place? {
        guard let screen = list.screen ?? NSScreen.main else { return nil }
        // Inside the app's window: a glance at a file has no business over other apps.
        let window = list.parent?.frame ?? screen.visibleFrame
        let bounds = window.intersection(screen.visibleFrame)
            .insetBy(dx: FloatingCard.screenMargin, dy: FloatingCard.screenMargin)
        let card = list.frame.insetBy(dx: FloatingCard.shadowMargin, dy: FloatingCard.shadowMargin)
        let kept = panel?.shownFrame != nil ? [side] : []
        for side in kept + [ChangedFilePlacement.side(list: card, bounds: bounds)] {
            let room = ChangedFilePlacement.room(on: side, list: card, bounds: bounds)
            if room.width >= ChangedFilePlacement.minimumWidth, room.height >= ChangedFilePlacement.minimumHeight {
                return Place(side: side, list: card, bounds: bounds, room: room)
            }
        }
        return nil
    }

    private func show(_ diff: FileDiff, at place: Place, over list: FloatingPanel, isUpdate: Bool = false) -> Bool {
        guard let theme, let anchor else { return false }
        let before = panel?.shownFrame
        let listMoved = list.frame != listFrame
        side = place.side
        let panel = panel ?? ChangedFilePanel()
        self.panel = panel
        panel.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        shownDiff = diff
        listFrame = list.frame
        rowsOffset = Self.rowsOffset(of: anchor, in: list)
        panel.peek.onReference = reference
        panel.peek.onSelectionChange = { [weak self] in self?.selectionChanged() }
        let size = panel.peek.configure(
            diff: diff, keepsScroll: isUpdate, maxWidth: place.room.width, maxHeight: place.room.height,
            typography: Typography.shared.snapshot, theme: theme)
        var frame = ChangedFilePlacement.frame(size: size, side: place.side, list: place.list, bounds: place.bounds)
        if isUpdate, !listMoved, place.side == .above, panel.peek.selection != nil, let before {
            // Room for the bar goes down over the list, so the lines stay under the pointer.
            frame.origin.y = before.maxY - frame.height
        }
        panel.show(frame, over: list, fades: before == nil, isUpdate: isUpdate)
        return true
    }

    /// The card makes room for the bar, or takes it back.
    private func selectionChanged() {
        guard panel?.shownFrame != nil, let shownDiff, let list = anchor?.window as? FloatingPanel,
              let place = place(beside: list) else { return }
        _ = show(shownDiff, at: place, over: list, isUpdate: true)
    }

    private func hidePanel(animated: Bool) { panel?.hide(animated: animated) }
}

/// The diff's window: a child of the list's, so a click in it isn't a click outside the list.
/// It never becomes key, so the list keeps Esc and the arrow keys.
final class ChangedFilePanel: NSPanel {
    let peek = RowPeekView()
    /// Its frame while it shows, not while it fades out.
    private(set) var shownFrame: CGRect?
    /// Bumped on every show and hide, so a late fade-out can't take down a new diff.
    private var generation = 0

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        // The system's shadow, not a drawn one: that needs a transparent rim, which would lie
        // over the list and take its hover.
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        isMovable = false
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        peek.fillsWindow(cornerRadius: FloatingCard.cornerRadius)
        contentView = peek
        setAccessibilityElement(false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(_ frame: CGRect, over list: NSWindow, fades: Bool, isUpdate: Bool = false) {
        generation += 1
        shownFrame = frame
        ignoresMouseEvents = false
        setFrame(frame, display: true)
        if parent !== list {
            parent?.removeChildWindow(self)
            list.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
        invalidateShadow()
        if fades, !Motion.appKitReduceMotion {
            alphaValue = 0
            fade(to: 1, duration: Motion.scaled(Motion.peekEnterDuration))
        } else {
            fade(to: 1, duration: 0)
        }
        if peek.isScrollable, !isUpdate { peek.flashScrollers() }
    }

    func hide(animated: Bool) {
        guard shownFrame != nil || (!animated && isVisible) else { return }
        shownFrame = nil
        peek.clearSelection()
        ignoresMouseEvents = true
        generation += 1
        let current = generation
        let duration = animated && !Motion.appKitReduceMotion ? Motion.scaled(Motion.peekExitDuration) : 0
        guard duration > 0 else {
            remove()
            return
        }
        fade(to: 0, duration: duration)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { [weak self] in
            guard let self, self.generation == current else { return }
            self.remove()
        }
    }

    private func remove() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    private func fade(to alpha: CGFloat, duration: TimeInterval) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = Motion.easeOut
            animator().alphaValue = alpha
        }
    }
}

/// Behind the list, for `ChangedFilePeek` to find its window.
struct ChangedFilePeekAnchor: NSViewRepresentable {
    let peek: ChangedFilePeek

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        peek.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { peek.anchor = view }
}

/// The patches of a closed session's recorded changes, by absolute path. A reference, so a
/// hover that began before they were read finds them.
@MainActor
final class ClosedSessionPatches {
    private var files: [String: FileDiff] = [:]
    private var source: RecordedChanges?
    /// A task of its own, which every caller waits for: the card that asked first can close
    /// while the slides opened from it still need the patches.
    private var reading: Task<[String: FileDiff]?, Never>?
    private let read: (RecordedChanges) async -> [String: FileDiff]?

    init(read: @escaping (RecordedChanges) async -> [String: FileDiff]? = {
        await GitDiffProvider().recordedPatches(of: $0)
    }) {
        self.read = read
    }

    func load(_ recorded: RecordedChanges?) async {
        if recorded != source {
            source = recorded
            files = [:]
            reading = recorded.map { recorded in Task { [read] in await read(recorded) } }
        }
        guard let reading else { return }
        let patches = await reading.value
        guard self.reading == reading else { return }
        if let patches {
            files = patches
        } else {
            source = nil
            self.reading = nil
        }
    }

    func diff(of file: SessionResults.ChangedFile) -> FileDiff? {
        file.absolutePath.flatMap { files[$0] }?.forPeek
    }
}

extension SessionChangesStore {
    /// The diff behind a file the Changes card lists. Those files come from the title's count,
    /// which has no patches and its own IDs for recorded ones.
    func diff(of file: SessionResults.ChangedFile, in directory: String) -> FileDiff? {
        let files = files(for: .session)
        let match = files.first { $0.id == file.id } ?? {
            guard let path = file.absolutePath else { return files.first { $0.path == file.path } }
            return files.first { $0.resolvedPath(in: directory) == path }
        }()
        return match?.forPeek
    }
}

extension FileDiff {
    /// Lines a peek lays out. A commit's patch, unlike an edit's, can be any length.
    static let maxPeekLines = 1000
    /// Characters of each: a minified file is one line of them.
    static let maxPeekColumns = 1000

    /// Ready to peek: parsed if that was put off, and cut to `maxPeekLines`. Nil without a
    /// line to show (a binary file, or a patch that isn't read yet).
    var forPeek: FileDiff? {
        var room = Self.maxPeekLines
        var shown: [DiffHunk] = []
        var isCut = false
        for hunk in hunks.isEmpty ? DiffParser.parseHunks(rawPatch, idPrefix: path) : hunks {
            guard room > 0 else {
                isCut = true
                break
            }
            if hunk.lines.count > room { isCut = true }
            let lines = hunk.lines.prefix(room).map { line in
                guard line.text.utf16.count > Self.maxPeekColumns else { return line }
                isCut = true
                return DiffLine(
                    id: line.id, kind: line.kind,
                    oldLineNumber: line.oldLineNumber, newLineNumber: line.newLineNumber,
                    text: line.text.prefix(Self.maxPeekColumns) + "…")
            }
            room -= lines.count
            shown.append(DiffHunk(
                id: hunk.id, header: hunk.header, oldStart: hunk.oldStart, oldCount: hunk.oldCount,
                newStart: hunk.newStart, newCount: hunk.newCount, lines: lines))
        }
        guard !shown.isEmpty else { return nil }
        // No absolute path: that offers the unchanged lines around a hunk, which a peek can't open.
        return FileDiff(
            id: id, path: path, kind: kind, added: added, removed: removed, hunks: shown,
            lastModifiedAt: lastModifiedAt, truncated: truncated || isCut, language: language)
    }
}
