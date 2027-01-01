import Foundation

enum CurtainEdge {
    /// Soft 1.5-row (~30pt) feather matching Ghostty Smooth's curtain reveal, as a fraction of
    /// the row. The mask's leading (fully transparent) edge sits at `progress * (1 + fraction)`.
    static func featherFraction(rowHeight: CGFloat) -> CGFloat {
        min(0.45, 30.0 / max(1, rowHeight))
    }
}

/// Purely visual FIFO reveal queue over laid-out transcript blocks.
///
/// Mirrors Ghostty Smooth's `State.zig` reveal queue:
/// - **Ink sweep** (`.inkSweep`, used for prose in `.typed` mode): uncovers settled lines
///   left-to-right at 280 cells/s (~2240 pt/s) up to 2400 cells/s, 2.0s catch-up.
/// - **Curtain** (`.curtain`, used for code/tables/tools/diffs in `.typed` mode and all blocks
///   in `.rows` mode): compositor-only top-to-bottom gradient mask at 16–70 rows/s (320–1400 pt/s),
///   0.9s catch-up, so it keeps up with the scroll glide.
/// - **Monotonic speed:** speed never decreases mid-reveal (`max(speed, targetSpeed)`).
/// - **Lag limit:** text shows within `lagLimit` of arriving. Everything above speeds up as much
///   as that takes, and no more; what is overdue shows at once.
/// - **Open entries:** a block still being written (`isOpen`) is followed at the pace its text
///   arrives, and holds at its last word with the soft edge still on it until it settles or
///   the text pauses (`isPaused`).
/// - **Visibility gated:** holds an entry at 0 until its top enters the visible viewport, and
///   holds its frontier at `maxProgress` (the part of a tall block above the visible bottom)
///   until the scroll glide brings the rest into view.
struct RevealQueue {
    enum Style: Equatable {
        case inkSweep
        case curtain
    }

    struct Entry: Equatable {
        fileprivate(set) var itemID: String
        let style: Style
        /// Total extent to traverse: horizontal line points for `.inkSweep`, or height in pt for `.curtain`.
        var targetExtent: CGFloat
        /// Current frontier in points (`0...targetExtent`).
        var progress: CGFloat
        /// Current monotonic speed in points/sec.
        var speed: CGFloat
        /// Extra feather distance for `.inkSweep` so the leading feather exits the final line cleanly.
        var featherMargin: CGFloat
        /// The row's text is still arriving, so reaching the end of it isn't completion.
        var isOpen = false
        /// Times the slowest speed of a `.curtain`: a picture has nothing to read on the way down.
        var pace: CGFloat = 1
        /// An open row's text has stopped arriving, so the soft edge moves off its last word too.
        var isPaused = false
        /// How far the row's content reached at each time it grew, oldest first, for what isn't
        /// revealed yet.
        fileprivate var arrivals: [Arrival] = []
        /// When the row first came into view.
        fileprivate var seenAt: TimeInterval?
        /// Closed, but not measured since: its last text is still to be counted.
        fileprivate var isClosing = false

        fileprivate struct Arrival: Equatable {
            var extent: CGFloat
            let at: TimeInterval
        }

        /// How far the frontier goes on the text there is.
        var span: CGFloat {
            guard isOpen, !isPaused else { return targetExtent + featherMargin }
            // A curtain's soft edge leads its frontier.
            return style == .curtain ? targetExtent / leadFactor : targetExtent
        }

        /// How far ahead of a curtain's frontier the first hint of the content is.
        private var leadFactor: CGFloat { 1 + CurtainEdge.featherFraction(rowHeight: targetExtent) }

        /// The row was measured, or its content grew at `now`.
        fileprivate mutating func setExtent(_ extent: CGFloat, at now: TimeInterval) {
            let lead = progress * leadFactor
            targetExtent = max(1, extent)
            // The soft edge is a share of the height: keep it where it is on screen, or lines
            // already shown would fade again as the row grows.
            if style == .curtain, progress > 0 { progress = min(targetExtent, lead / leadFactor) }
            if isOpen || isClosing, let last = arrivals.last, targetExtent > last.extent + 0.5, now > last.at {
                arrivals.append(Arrival(extent: targetExtent, at: now))
            } else if arrivals.isEmpty {
                arrivals.append(Arrival(extent: targetExtent, at: now))
            } else {
                arrivals[arrivals.count - 1].extent = targetExtent
            }
            isClosing = false
        }

        /// Everything there is to show of a row still being written is shown.
        var isWaitingForText: Bool { isOpen && progress >= span - 0.01 }

        var normalizedProgress: CGFloat {
            let total = max(1, targetExtent)
            return min(1, max(0, progress / total))
        }

        var isComplete: Bool {
            !isOpen && progress >= targetExtent + featherMargin
        }
    }

    struct StepUpdate: Equatable {
        let itemID: String
        let style: Style
        /// `nil` once complete (clears mask/frontier).
        let frontier: CGFloat?
        /// Normalized `0...1` progress for `.curtain` (`nil` once complete).
        let curtainProgress: CGFloat?
    }

    /// How far behind the newest word the edge of an open entry trails.
    static let openCatchUpSeconds: CGFloat = 0.25
    /// The longest text stays hidden after it arrives, while the reader follows it.
    static let lagLimit: TimeInterval = 1.0
    /// How much of that the scroll may take to bring it on screen.
    static let scrollLagLimit: TimeInterval = 0.7

    private(set) var entries: [Entry] = []
    /// Time spent revealing. It stands still while nothing on screen is left to reveal, so rows
    /// waiting out of sight don't fall due.
    private var now: TimeInterval = 0

    var isEmpty: Bool { entries.isEmpty }

    mutating func reset() {
        entries.removeAll(keepingCapacity: true)
    }

    /// Update the settle margin on queued `.inkSweep` entries (e.g. when the playground's band
    /// slider widens mid-stream) so blocks finish animating instead of snapping early.
    mutating func updateFeatherMargin(_ margin: CGFloat) {
        let clamped = max(0, margin)
        for i in entries.indices where entries[i].style == .inkSweep {
            entries[i].featherMargin = clamped
        }
    }

    mutating func enqueue(
        itemID: String, style: Style, targetExtent: CGFloat, featherMargin: CGFloat = 48,
        isOpen: Bool = false, progress: CGFloat = 0, pace: CGFloat = 1
    ) {
        if entries.contains(where: { $0.itemID == itemID }) { return }
        let safeExtent = max(1, targetExtent)
        let margin: CGFloat = (style == .inkSweep) ? featherMargin : 0
        entries.append(Entry(
            itemID: itemID,
            style: style,
            targetExtent: safeExtent,
            progress: progress,
            speed: 0,
            featherMargin: margin,
            isOpen: isOpen,
            pace: pace,
            arrivals: [.init(extent: safeExtent, at: now)]))
    }

    /// The row's text is all there: run on to the end at the usual pace.
    mutating func close(itemID: String) {
        guard let idx = entries.firstIndex(where: { $0.itemID == itemID && $0.isOpen }) else { return }
        entries[idx].isOpen = false
        entries[idx].isClosing = true
        entries[idx].speed = 0
    }

    mutating func setPaused(_ isPaused: Bool, itemID: String) {
        guard let idx = entries.firstIndex(where: { $0.itemID == itemID && $0.isOpen }) else { return }
        entries[idx].isPaused = isPaused
    }

    mutating func updateExtent(for itemID: String, targetExtent: CGFloat) {
        guard let idx = entries.firstIndex(where: { $0.itemID == itemID }) else { return }
        entries[idx].setExtent(targetExtent, at: now)
    }

    /// At least this much of the row shows already, as its text was laid out again.
    mutating func advance(itemID: String, to progress: CGFloat) {
        guard let idx = entries.firstIndex(where: { $0.itemID == itemID }) else { return }
        entries[idx].progress = max(entries[idx].progress, progress)
    }

    mutating func rename(_ itemID: String, to newID: String) {
        guard let idx = entries.firstIndex(where: { $0.itemID == itemID }) else { return }
        entries[idx].itemID = newID
    }

    mutating func remove(itemID: String) {
        entries.removeAll { $0.itemID == itemID }
    }

    /// Immediately complete and return updates for any queued entries satisfying `predicate`
    /// (e.g. offscreen items above the viewport after clicking "Jump to bottom").
    mutating func completeEntries(where predicate: (String) -> Bool) -> [StepUpdate] {
        completeEntriesMatching { predicate($0.itemID) }
    }

    /// Immediately complete and return updates for any queued entries satisfying `predicate`
    /// on the full entry state (e.g. partially revealed entries when the display link pauses).
    mutating func completeEntriesMatching(where predicate: (Entry) -> Bool) -> [StepUpdate] {
        var updates: [StepUpdate] = []
        entries.removeAll { entry in
            if predicate(entry) {
                updates.append(StepUpdate(
                    itemID: entry.itemID,
                    style: entry.style,
                    frontier: nil,
                    curtainProgress: nil))
                return true
            }
            return false
        }
        return updates
    }

    /// Current reveal state for a newly mounted view so scrolled-in queued items start hidden.
    func state(for itemID: String) -> StepUpdate? {
        guard let entry = entries.first(where: { $0.itemID == itemID }) else { return nil }
        switch entry.style {
        case .inkSweep:
            return StepUpdate(itemID: itemID, style: .inkSweep, frontier: entry.progress, curtainProgress: nil)
        case .curtain:
            return StepUpdate(itemID: itemID, style: .curtain, frontier: nil, curtainProgress: entry.normalizedProgress)
        }
    }

    /// Advance the head reveal entry by `dt` seconds, gated on `isVisible(itemID)`.
    ///
    /// `maxProgress` caps the head's frontier (in the entry's own progress units) at what is
    /// on screen; `nil`, or a cap past the end, lets it run to completion. A tall block's sweep
    /// can outrun the scroll glide, so without the cap its lower lines are revealed below the
    /// fold and then glide up already drawn.
    mutating func step(
        dt: TimeInterval,
        speedMultiplier: CGFloat = 1.0,
        isVisible: (String) -> Bool,
        maxProgress: (Entry) -> CGFloat? = { _ in nil }
    ) -> [StepUpdate] {
        guard !entries.isEmpty else { return [] }
        let clampedDt = CGFloat(min(max(dt, 1.0 / 240.0), 0.05))
        // Down to 0.05x so the reveal playground can slow the sweep enough to study effects.
        let mult = max(0.05, speedMultiplier)
        now += TimeInterval(clampedDt)
        let boost = lagBoost(dt: clampedDt, mult: mult, isVisible: isVisible, maxProgress: maxProgress)
        var updates: [StepUpdate] = []
        var remainingDt = clampedDt

        while !entries.isEmpty && remainingDt > 0.0001 {
            let head = entries[0]
            if !isVisible(head.itemID) {
                // Visibility gate: hold reveal until the item glides into view above the clip edge.
                break
            }

            if head.isWaitingForText { break }

            let totalSpan = head.span
            let paced = pacedSpeed(of: head, mult: mult)
            entries[0].speed = paced
            let speed = paced * boost

            let distNeeded = max(0, totalSpan - head.progress)
            var distStep = speed * remainingDt

            if let cap = maxProgress(head), cap < totalSpan {
                let room = cap - head.progress
                // Held at the fold: no update, so the caller sees the reveal as waiting.
                if room <= 0.01 { break }
                // `room < distNeeded`, so this always takes the partial-advance branch below.
                distStep = min(distStep, room)
            }

            if distStep >= distNeeded, !head.isOpen {
                let completedID = head.itemID
                let completedStyle = head.style
                entries.removeFirst()
                updates.append(StepUpdate(itemID: completedID, style: completedStyle, frontier: nil, curtainProgress: nil))
                let usedDt = speed > 0 ? (distNeeded / speed) : remainingDt
                remainingDt = max(0, remainingDt - usedDt)
            } else {
                entries[0].progress += min(distStep, distNeeded)
                let updated = entries[0]
                switch updated.style {
                case .inkSweep:
                    updates.append(StepUpdate(
                        itemID: updated.itemID,
                        style: .inkSweep,
                        frontier: updated.progress,
                        curtainProgress: nil))
                case .curtain:
                    updates.append(StepUpdate(
                        itemID: updated.itemID,
                        style: .curtain,
                        frontier: nil,
                        curtainProgress: updated.normalizedProgress))
                }
                remainingDt = 0
            }
        }

        return updates
    }

    /// The speed `entry` reveals at while there is no hurry.
    private func pacedSpeed(of entry: Entry, mult: CGFloat) -> CGFloat {
        let minSpeed: CGFloat
        let maxSpeed: CGFloat
        let catchUp: CGFloat
        switch entry.style {
        case .inkSweep:
            // Ghostty Smooth: 280 cells/s min (~2240 pt/s), 2400 cells/s max, 2.0s catch-up.
            minSpeed = 2240.0 * mult
            maxSpeed = 19200.0 * mult
            catchUp = 2.0 / mult
        case .curtain:
            minSpeed = 320.0 * mult * entry.pace
            maxSpeed = 1400.0 * mult
            catchUp = 0.9 / mult
        }
        if entry.isOpen {
            // Words land a few at a time: ease towards the newest rather than dashing
            // to it and stopping, so the edge moves steadily at the model's own pace.
            let slowest: CGFloat = entry.isPaused ? 240 : 60
            return min(maxSpeed, max(slowest * mult, (entry.span - entry.progress) / Self.openCatchUpSeconds * mult))
        }
        let backlog = entries.reduce(CGFloat(0)) {
            guard $1.style == entry.style else { return $0 }
            return $0 + max(0, $1.targetExtent + $1.featherMargin - $1.progress)
        }
        // Monotonic speed: never decelerate mid-reveal.
        return max(entry.speed, min(maxSpeed, max(minSpeed, backlog / max(0.1, catchUp))))
    }

    /// How many times faster than its usual pace the queue must go for everything on screen to
    /// show within `lagLimit` of arriving. What is out of sight is in no hurry, and leaves time
    /// to be seen arriving once it does come into view.
    private mutating func lagBoost(
        dt: CGFloat, mult: CGFloat, isVisible: (String) -> Bool, maxProgress: (Entry) -> CGFloat?
    ) -> CGFloat {
        let limit = Self.lagLimit / TimeInterval(mult)
        let scrollLimit = Self.scrollLagLimit / TimeInterval(mult)
        var boost: CGFloat = 1
        // How long the rows before this one take at their usual pace.
        var wait: CGFloat = 0
        for index in entries.indices {
            guard isVisible(entries[index].itemID) else { break }
            let seenAt = entries[index].seenAt ?? now
            entries[index].seenAt = seenAt
            var entry = entries[index]
            let shown = entry.isWaitingForText ? entry.targetExtent : entry.progress
            entry.arrivals.removeAll { $0.extent <= shown }
            entries[index].arrivals = entry.arrivals
            let speed = pacedSpeed(of: entry, mult: mult)
            let cap = maxProgress(entry) ?? .infinity
            for arrival in entry.arrivals {
                let extent = min(cap, arrival == entry.arrivals.last ? entry.span : arrival.extent)
                let left = max(dt, CGFloat(limit - (now - max(arrival.at, seenAt - scrollLimit))))
                boost = max(boost, (wait + max(0, extent - entry.progress) / speed) / left)
            }
            if cap < entry.span { break }
            wait += max(0, entry.span - entry.progress) / speed
        }
        return boost
    }
}
