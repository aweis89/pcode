import AppKit
import SwiftUI

/// Letters on what you can see (`⌃ j`): each sidebar row on screen gets one, and pressing it
/// opens that row. `PCodeQuickKeys` feeds it keys. Rows opt in with `quickJump`, so anything
/// else that should be reachable this way needs only the modifier.
@MainActor
final class PCodeQuickJump: ObservableObject {
    /// The workspace whose rows are lettered; nil when not jumping.
    @Published private(set) var workspaceID: ObjectIdentifier?
    @Published private(set) var labels: [UUID: String] = [:]
    /// The first letter of a two-letter label.
    @Published private(set) var typed = ""

    /// Counts the jumps. A row takes the number as it is drawn, so one that has been removed
    /// and is only fading out still has an old one and gets no letter.
    private(set) var round = 0
    let targets = NSHashTable<PCodeQuickJumpMarker>.weakObjects()
    /// Letters typed before the rows had theirs, so `⌃ j a` works at full speed.
    private var early: [Character] = []
    private var work: DispatchWorkItem?

    /// Home row first: the rows at the top of the list get the easiest letters.
    static let letters = Array("asdfghjklqwertyuiopzxcvbnm")
    /// How long to wait for rows to mount: an auto-hidden sidebar has to open first.
    private static let patience: TimeInterval = 0.8

    /// `count` labels, none the start of another. One letter each while they last; past
    /// that the letters at the end of the list each lead to a second one.
    static func labels(_ count: Int) -> [String] {
        let size = letters.count
        guard count > size else { return letters.prefix(max(0, count)).map(String.init) }
        let leads = min(size, (count - size + size - 2) / (size - 1))
        let singles = letters.dropLast(leads).map(String.init)
        let pairs = letters.suffix(leads).flatMap { lead in letters.map { String([lead, $0]) } }
        return Array((singles + pairs).prefix(count))
    }

    // MARK: Listening

    /// `ready` runs once: with the keys typed meanwhile, or nil if there was nothing to letter.
    /// `settling` when the list is about to animate, which it may not have begun yet.
    func start(in workspace: PCodeWorkspace, settling: Bool = false, ready: @escaping ([Character]?) -> Void) {
        end()
        round += 1
        workspaceID = ObjectIdentifier(workspace)
        attempt(
            until: ProcessInfo.processInfo.systemUptime + Self.patience, after: settling ? 0.25 : 0.01, seen: [:], ready)
    }

    func end() {
        work?.cancel()
        work = nil
        early = []
        guard workspaceID != nil else { return }
        workspaceID = nil
        labels = [:]
        typed = ""
    }

    /// Letters wait for the rows to stop moving: given out mid-animation, some would go to
    /// rows on their way off screen. Only heights count, so a sidebar sliding in is fine.
    private func attempt(
        until deadline: TimeInterval, after delay: TimeInterval, seen: [UUID: CGFloat],
        _ ready: @escaping ([Character]?) -> Void
    ) {
        schedule(after: delay) { [weak self] in
            guard let self else { return }
            let places = Dictionary(
                self.shownTargets.map { ($0.id, $0.convert($0.bounds, to: nil).minY.rounded()) }, uniquingKeysWith: { a, _ in a })
            let late = ProcessInfo.processInfo.systemUptime >= deadline
            if places == seen || late, self.assign() {
                let keys = self.early
                self.early = []
                ready(keys)
            } else if late {
                ready(nil)
            } else {
                self.attempt(until: deadline, after: 0.02, seen: places, ready)
            }
        }
    }

    private func schedule(after delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        work?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { body() } }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Letter the rows on screen, top to bottom. False if there are none yet.
    @discardableResult
    private func assign() -> Bool {
        let shown = shownTargets
        guard !shown.isEmpty else { return false }
        typed = ""
        labels = Dictionary(zip(shown.map(\.id), Self.labels(shown.count)), uniquingKeysWith: { first, _ in first })
        announce(shown)
        return true
    }

    private var shownTargets: [PCodeQuickJumpMarker] {
        targets.allObjects
            .filter { $0.round == round }
            .compactMap { marker in marker.shownFrame.map { (marker, $0) } }
            // Window coordinates run upwards.
            .sorted { ($0.1.maxY, $1.1.minX) > ($1.1.maxY, $0.1.minX) }
            .map(\.0)
    }

    // MARK: Keys

    enum Outcome {
        /// Run it once Quick Keys has closed.
        case open(() -> Void)
        case waiting
        case miss
    }

    /// Shift on the last letter opens the row alongside.
    func press(_ character: Character) -> Outcome {
        guard !labels.isEmpty else {
            early.append(character)
            return .waiting
        }
        let keys = typed + character.lowercased()
        if let id = labels.first(where: { $0.value == keys })?.key {
            guard let target = targets.allObjects.first(where: { $0.id == id && $0.round == round }),
                  target.window != nil else { return .miss }
            return .open(character.isUppercase ? target.alongside : target.open)
        }
        guard labels.values.contains(where: { $0.hasPrefix(keys) }) else { return .miss }
        typed = keys
        return .waiting
    }

    /// Take back the first letter of two. False if there is none.
    func delete() -> Bool {
        guard !typed.isEmpty else { return false }
        typed = ""
        // Letters a scroll left waiting.
        reletter(after: 0)
        return true
    }

    /// Scroll the list most of a page and letter what that brings up. False at either end.
    func page(down: Bool) -> Bool {
        guard let scroll = list else { return false }
        let clip = scroll.contentView
        let step = clip.bounds.height * 0.8 * (down == clip.isFlipped ? 1 : -1)
        let wanted = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: step)).origin
        guard abs(wanted.y - clip.bounds.origin.y) > 1 else { return false }
        clip.scroll(to: wanted)
        scroll.reflectScrolledClipView(clip)
        typed = ""
        reletter(after: 0.02)
        return true
    }

    /// The pointer scrolled something. Only the list itself brings up different rows.
    func scrolled(by event: NSEvent) {
        guard let list, event.window === list.window,
              list.bounds.contains(list.convert(event.locationInWindow, from: nil)) else { return }
        reletter(after: 0.15)
    }

    private var list: NSScrollView? {
        targets.allObjects.lazy.filter { $0.round == self.round }.compactMap(\.outermostScrollView).first
    }

    /// Letter what is on screen now. Never halfway through a two-letter label: the second
    /// letter would then open whichever row that letter had just been given to.
    func reletter(after delay: TimeInterval) {
        guard !labels.isEmpty else { return }
        schedule(after: delay) { [weak self] in
            guard let self, self.typed.isEmpty else { return }
            self.assign()
        }
    }

    /// Focus never moves here, so VoiceOver has to be told the letters.
    private func announce(_ shown: [PCodeQuickJumpMarker]) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let window = shown.first?.window else { return }
        let rows = shown.map { "\(labels[$0.id] ?? ""), \($0.title())" }.joined(separator: "; ")
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: rows, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// Where a lettered row is and what it opens. A view, because only AppKit can say how much of
/// a row its scroll views leave showing.
final class PCodeQuickJumpMarker: NSView {
    var id = UUID()
    var round = 0
    var title: () -> String = { "" }
    var open: () -> Void = {}
    var alongside: () -> Void = {}

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Its frame in the window, or nil if its letter would be scrolled out of sight.
    fileprivate var shownFrame: NSRect? {
        guard window != nil, bounds.height > 1, !isHiddenOrHasHiddenAncestor else { return nil }
        var shown = bounds
        var ancestor = superview
        while let view = ancestor {
            if view is NSClipView { shown = shown.intersection(convert(view.bounds, from: view)) }
            ancestor = view.superview
        }
        // The top is where the letter goes.
        guard shown.maxY > bounds.maxY - 2, shown.height >= min(bounds.height, 24) - 2 else { return nil }
        return convert(bounds, to: nil)
    }

    /// The whole list, not a project's own scrolling section inside it.
    fileprivate var outermostScrollView: NSScrollView? {
        var found = enclosingScrollView
        while let outer = found?.enclosingScrollView { found = outer }
        return found
    }
}

private struct PCodeQuickJumpMarkerView: NSViewRepresentable {
    let id: UUID
    let round: Int
    let title: () -> String
    let open: () -> Void
    let alongside: () -> Void

    func makeNSView(context: Context) -> PCodeQuickJumpMarker {
        let view = PCodeQuickJumpMarker()
        PCodeQuickKeys.shared.jump.targets.add(view)
        return view
    }

    func updateNSView(_ view: PCodeQuickJumpMarker, context: Context) {
        view.id = id
        view.round = round
        view.title = title
        view.open = open
        view.alongside = alongside
    }
}

/// Nothing until someone jumps, then the row's marker and its letter. Its own view, so the
/// row under it isn't redrawn.
@MainActor
private struct PCodeQuickJumpBadge: View {
    let workspaceID: ObjectIdentifier
    let title: () -> String
    let open: () -> Void
    let alongside: () -> Void
    let trailingInset: CGFloat
    @ObservedObject private var jump = PCodeQuickKeys.shared.jump
    @State private var id = UUID()

    var body: some View {
        if jump.workspaceID == workspaceID {
            PCodeQuickJumpMarkerView(
                id: id, round: jump.round, title: title, open: open, alongside: alongside)
                // Beside the title, clear of the session's age.
                .overlay(alignment: .topTrailing) {
                    if let label = jump.labels[id], label.hasPrefix(jump.typed) {
                        HStack(spacing: 2) {
                            ForEach(Array(label.dropFirst(jump.typed.count).enumerated()), id: \.offset) { _, letter in
                                PCodeQuickKeycap(key: String(letter), size: .small, highlighted: true)
                            }
                        }
                        .padding(.trailing, trailingInset)
                        .padding(.top, 4)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// Give this row a letter while jumping. `clearsAge` on one-line session rows, where the
    /// age ends the title's own line rather than the one below.
    func quickJump(
        in workspace: PCodeWorkspace, title: @escaping @autoclosure () -> String, clearsAge: Bool = false,
        open: @escaping () -> Void, alongside: @escaping () -> Void
    ) -> some View {
        quickJump(in: ObjectIdentifier(workspace), title: title(), clearsAge: clearsAge, open: open, alongside: alongside)
    }

    func quickJump(
        in workspaceID: ObjectIdentifier, title: @escaping @autoclosure () -> String, clearsAge: Bool = false,
        open: @escaping () -> Void, alongside: @escaping () -> Void
    ) -> some View {
        overlay {
            PCodeQuickJumpBadge(
                workspaceID: workspaceID, title: title, open: open, alongside: alongside, trailingInset: clearsAge ? 38 : 6)
        }
    }

    /// A letter for a row that brings up more rows, which then get theirs.
    func quickJump(
        in workspace: PCodeWorkspace, more title: String, clearsAge: Bool = false, reveal: @escaping () -> Void
    ) -> some View {
        let open = {
            reveal()
            PCodeQuickKeys.shared.startJump(in: workspace, settling: true)
        }
        // Full width, so its letter lines up with the rows'.
        return frame(maxWidth: .infinity, alignment: .leading)
            .quickJump(in: workspace, title: title, clearsAge: clearsAge, open: open, alongside: open)
    }
}
