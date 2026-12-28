import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Matches pcode's `paced_scrollback` preference (`"rows"`, `"typed"`, `"off"`).
enum StreamingPaceMode: String, CaseIterable, Equatable {
    case rows
    case typed
    case off

    /// Read pcode's `preferences.json` (the same file `Preferences.set` writes) as a local
    /// fallback. Unset is `.typed` here and `rows` in a terminal. Live host sessions override this when connected.
    static func loadDefaultFromPreferences(_ preferences: [String: Any] = Preferences.load()) -> StreamingPaceMode {
        (preferences["paced_scrollback"] as? String).flatMap(Self.init(rawValue:)) ?? .typed
    }
}

/// Stage 1 of the settle-then-reveal pipeline (mirrors pcode's `settled_lines()`).
///
/// Buffers incoming `TextDelta`s and commits ONLY settled top-level Markdown blocks that
/// later text cannot mutate — eliminating raw `**bold` / `` `code `` snapping and mid-word
/// line re-wraps. Settled blocks are laid out once at final geometry and then uncovered by
/// `RevealQueue`.
///
/// Keep one owner of the growing string, so appending a token doesn't copy all preceding
/// bytes.
final class MarkdownSettler {
    private(set) var fullMarkdown = ""
    private(set) var lastParsedBlocks: [MarkdownBlock] = []
    private var settledBlockCount = 0
    private var windowStart = 0
    private var tailStart = 0
    private var emittedInWindow = 0
    private var nextProbe = 0
    private var probeOnBlank = false
    private var openFence: String?
    /// Where the last complete line ends, in bytes.
    private(set) var completeLineEnd = 0
    private(set) var streamingParseBytes = 0

    /// Whether the open block is a top-level code fence.
    var isInsideFence: Bool { openFence != nil }

    /// Source of the blocks still open: everything not yet returned by `append`.
    var unsettledTail: String {
        let bytes = fullMarkdown.utf8
        return String(fullMarkdown[bytes.index(bytes.startIndex, offsetBy: tailStart)...])
    }

    var hasUnsettledTail: Bool {
        let bytes = fullMarkdown.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: tailStart)
        return !fullMarkdown[start...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func reset() {
        fullMarkdown = ""
        lastParsedBlocks = []
        settledBlockCount = 0
        windowStart = 0
        tailStart = 0
        emittedInWindow = 0
        nextProbe = 0
        probeOnBlank = false
        openFence = nil
        completeLineEnd = 0
        streamingParseBytes = 0
    }

    func append(_ delta: String) -> [MarkdownBlock] {
        let oldCount = fullMarkdown.utf8.count
        fullMarkdown.append(delta)
        // Only inspect the new bytes, even on very long unterminated lines. Parse through
        // the last LF (including split CRLF), never a partial line such as a lone table pipe.
        guard let lf = delta.utf8.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let end = oldCount + delta.utf8.distance(from: delta.startIndex, to: lf) + 1
        let bytes = fullMarkdown.utf8
        let stop = bytes.index(bytes.startIndex, offsetBy: end)
        let previousEnd = completeLineEnd
        completeLineEnd = end
        if end < nextProbe, let fence = openFence, let marker = fence.utf8.first {
            // A blank inside a long code sample mustn't exhaust the probe budget
            // and hide its closing fence (and the prose after it) until finish().
            // Check newly completed lines only, including split markers and CRLF.
            let from = bytes.index(bytes.startIndex, offsetBy: previousEnd)
            let lines = bytes[from..<stop].split { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }
            guard lines.contains(where: { line in
                let content = line.drop { $0 == UInt8(ascii: " ") }
                return line.count - content.count <= 3 && content.starts(with: fence.utf8)
                    && content.drop { $0 == marker }.allSatisfy {
                        $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t")
                    }
            }) else { return [] }
            nextProbe = 0
        }
        if end < nextProbe {
            guard probeOnBlank else { return [] }
            let suffix = bytes[..<stop].suffix(3)
            guard suffix.suffix(2).elementsEqual("\n\n".utf8) || suffix.elementsEqual("\n\r\n".utf8) else { return [] }
            probeOnBlank = false
        } else {
            // A giant open block (or a window containing reference definitions) must
            // not cost a parse per line. Double the probe interval, allowing one extra
            // probe on a blank line so a long paragraph still settles promptly.
            let size = end - windowStart
            nextProbe = size >= 2048 ? end + size : end
            probeOnBlank = true
        }
        let start = bytes.index(bytes.startIndex, offsetBy: windowStart)
        streamingParseBytes += end - windowStart
        let prefix = TranscriptMarkdown.settledPrefix(of: String(fullMarkdown[start..<stop]))
        openFence = prefix.openFence
        let newlySettled = Array(prefix.blocks.dropFirst(emittedInWindow))
        settledBlockCount += newlySettled.count
        tailStart = max(tailStart, windowStart + prefix.bytes)
        if prefix.bytes > 0 && !prefix.retainContext {
            windowStart += prefix.bytes
            emittedInWindow = 0
            nextProbe = 0
        } else {
            emittedInWindow += newlySettled.count
        }
        return newlySettled
    }

    /// One authoritative parse for final reconciliation, including forward references.
    func finish() -> [MarkdownBlock] {
        lastParsedBlocks = TranscriptMarkdown.parseBlocks(fullMarkdown)
        let remaining = Array(lastParsedBlocks.dropFirst(settledBlockCount))
        settledBlockCount = lastParsedBlocks.count
        tailStart = fullMarkdown.utf8.count
        return remaining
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
        let itemID: String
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

/// Backlog-paced conveyor smooth-scroll glide for sticky-bottom streaming.
///
/// - `minSpeed = 180 pt/s` (~9 rows/s), `maxSpeed = 1400 pt/s` (~70 rows/s)
/// - `catchUpSeconds = 1.2s`: a bigger backlog moves faster, so it never falls far behind.
/// - While growth keeps arriving, the last stretch is spread out until the next one is due, so
///   streamed lines scroll as one steady motion instead of a dash and a stop each.
/// - With a `lagLimit`, growth comes into view within it: the glide speeds up as much as that
///   takes, past `maxSpeed` if need be, and jumps over what is overdue.
/// - It speeds up gently and brakes at a constant rate, coming to rest without a crawl.
struct SmoothScrollGlide: Equatable {
    var minSpeed: CGFloat
    var maxSpeed: CGFloat
    var catchUpSeconds: CGFloat
    var maxOffset: CGFloat

    /// Points remaining behind the target bottom origin (`> 0` while gliding downward).
    private(set) var remainingOffset: CGFloat = 0
    /// Current conveyor velocity in points/sec.
    private(set) var velocity: CGFloat = 0
    /// True while gently resuming after a return-to-pane dwell (uses `resumeSpeedMultiplier`
    /// and never clamps `remainingOffset` to `maxOffset`, so returning never jumps).
    private(set) var isResumeGlide: Bool = false
    /// Gentle speed multiplier used while catching up after returning to a paused pane.
    var resumeSpeedMultiplier: CGFloat = 0.8

    /// Braking rate into the bottom, in points/sec². Low for streamed text, which should come to
    /// rest softly; it caps the speed of a long glide, so a quick catch-up needs a higher one.
    var landingDeceleration: CGFloat
    /// Growth further apart than this has no rhythm worth pacing to.
    private static let longestArrivalGap: CGFloat = 1.0
    /// Smoothed time between growths. Kept when the glide lands, so a stream whose lines are
    /// each reached before the next still settles into its rhythm.
    private var arrivalGap: CGFloat?
    private var lastArrivalAt: TimeInterval?
    /// Glide time since the last growth.
    private var sinceArrival: CGFloat = 0

    /// How long a growth may stay below the fold, or nil for as long as the pace above takes.
    private let lagLimit: TimeInterval?
    /// Left for the soft landing, which is on screen but for its last line or two.
    private static let landingRoom: CGFloat = 40
    /// Where the bottom was after each growth still ahead, oldest first, on a scale where it is
    /// `bottom` now, and the glide time it happened at.
    private var growths: [Growth] = []
    private var bottom: CGFloat = 0
    private var elapsed: TimeInterval = 0

    private struct Growth: Equatable {
        var bottom: CGFloat
        let at: TimeInterval
    }

    var isActive: Bool {
        remainingOffset > 0.25
    }

    init(
        minSpeed: CGFloat = 180.0,
        maxSpeed: CGFloat = 1400.0,
        catchUpSeconds: CGFloat = 1.2,
        maxOffset: CGFloat = 2400.0,
        landingDeceleration: CGFloat = 700.0,
        lagLimit: TimeInterval? = nil
    ) {
        self.lagLimit = lagLimit
        self.minSpeed = max(20, minSpeed)
        self.maxSpeed = max(self.minSpeed, maxSpeed)
        self.catchUpSeconds = max(0.2, catchUpSeconds)
        self.maxOffset = max(64, maxOffset)
        self.landingDeceleration = max(100, landingDeceleration)
    }

    mutating func reset() {
        remainingOffset = 0
        velocity = 0
        isResumeGlide = false
        growths.removeAll(keepingCapacity: true)
        bottom = 0
    }

    /// Begin a gentle resume glide from zero velocity across `offset` points without clamping
    /// to `maxOffset`, so returning to a paused pane starts scrolling smoothly from where you left off.
    mutating func startResumeGlide(offset: CGFloat) {
        guard offset.isFinite, offset > 0.25 else {
            reset()
            return
        }
        reset()
        remainingOffset = offset
        isResumeGlide = true
    }

    /// Absorb a new bottom growth delta (`> 0` when content grew taller) into the active conveyor.
    mutating func addOffset(_ delta: CGFloat, at now: TimeInterval = CACurrentMediaTime()) {
        guard delta.isFinite, delta > 0.01 else { return }
        noteArrival(at: now)
        if isResumeGlide {
            remainingOffset += delta
        } else {
            remainingOffset = min(remainingOffset + delta, maxOffset)
            if lagLimit != nil {
                bottom += delta
                growths.append(Growth(bottom: bottom, at: elapsed))
            }
        }
    }

    private mutating func noteArrival(at now: TimeInterval) {
        if let last = lastArrivalAt {
            let gap = CGFloat(now - last)
            // Several rows measured in one pass are one arrival.
            guard gap > 0.03 else { return }
            arrivalGap = gap > Self.longestArrivalGap ? nil : arrivalGap.map { $0 * 0.7 + gap * 0.3 } ?? gap
        }
        lastArrivalAt = now
        sinceArrival = 0
    }

    /// Absorb a bottom shrink (e.g. an overestimated offscreen item measuring shorter) without
    /// pulling the viewport backward.
    mutating func absorbShrink(_ shrinkAmount: CGFloat) {
        guard shrinkAmount.isFinite, shrinkAmount > 0, remainingOffset > 0 else { return }
        remainingOffset = max(0, remainingOffset - shrinkAmount)
        bottom -= shrinkAmount
        for index in growths.indices { growths[index].bottom = min(growths[index].bottom, bottom) }
        if remainingOffset <= 0.25 {
            reset()
        }
    }

    /// Clamp `remainingOffset` downward when the user manually scrolls further toward the bottom
    /// during an active glide, so the next tick never snaps backward against their scroll.
    mutating func clampToRemaining(_ maxRemaining: CGFloat) {
        guard isActive, maxRemaining.isFinite else { return }
        let clamped = max(0, maxRemaining)
        if clamped <= 0.25 {
            reset()
        } else if clamped < remainingOffset {
            remainingOffset = clamped
        }
    }

    /// Advance the conveyor glide by `dt` seconds and return the new `remainingOffset`.
    @discardableResult
    mutating func step(dt: TimeInterval, speedMultiplier: CGFloat = 1.0) -> CGFloat {
        guard isActive else {
            reset()
            return 0
        }
        let clampedDt = CGFloat(min(max(dt, 1.0 / 240.0), 0.05))
        let resumeFactor: CGFloat = isResumeGlide ? max(0.2, resumeSpeedMultiplier) : 1.0
        let mult = max(0.15, speedMultiplier * resumeFactor)
        let effMin = minSpeed * mult
        let effMax = maxSpeed * mult
        let effCatchUp = max(0.15, catchUpSeconds / mult)

        sinceArrival += clampedDt
        elapsed += TimeInterval(clampedDt)
        let due = dueSpeed(dt: clampedDt, mult: mult)

        var floorSpeed = effMin
        if !isResumeGlide, let gap = arrivalGap {
            // Allow for a late arrival; once it is overdue, finish at the usual pace.
            let untilDue = gap * 1.25 - sinceArrival
            if untilDue > 0 { floorSpeed = min(effMin, remainingOffset / untilDue) }
        }
        let cruise = min(effMax, max(floorSpeed, remainingOffset / effCatchUp))
        let landing = sqrt(2 * landingDeceleration * mult * remainingOffset)
        let rawTarget = max(12, min(cruise, landing), due.speed)

        // Ease in, so new blocks never kick, but brake promptly enough to follow the landing.
        let blend = 1.0 - exp((rawTarget > velocity ? -8.0 : -24.0) * clampedDt)
        velocity = velocity + (rawTarget - velocity) * blend

        let advance = max(velocity * clampedDt, due.overdue)
        if advance >= remainingOffset - 0.25 {
            reset()
            return 0
        }
        remainingOffset -= advance
        return remainingOffset
    }

    /// The speed that brings every growth into view in time, and how far to go this frame for
    /// those already late.
    private mutating func dueSpeed(dt: CGFloat, mult: CGFloat) -> (speed: CGFloat, overdue: CGFloat) {
        guard let lagLimit else { return (0, 0) }
        let position = bottom - remainingOffset
        growths.removeAll { $0.bottom - position <= Self.landingRoom }
        var speed: CGFloat = 0
        var overdue: CGFloat = 0
        for growth in growths {
            let distance = growth.bottom - position - Self.landingRoom
            let left = CGFloat(lagLimit / TimeInterval(mult) - (elapsed - growth.at))
            if left <= dt { overdue = max(overdue, distance) }
            speed = max(speed, distance / max(left, dt))
        }
        return (speed, overdue)
    }
}

/// Per-frame Markdown block differ with open-fence detection.
struct StreamingMessageDiffer {
    struct OpenFence: Equatable {
        let prefixThroughOpeningLine: String
        let fenceChar: Character
        let fenceLength: Int
        let language: String?
        let body: String
    }

    struct DiffResult: Equatable {
        let commonPrefixCount: Int
        let newBlocks: [MarkdownBlock]
        let usedOpenFenceFastPath: Bool
    }

    private(set) var rawMarkdown: String = ""
    private(set) var blocks: [MarkdownBlock] = []
    private(set) var lastUpdateUsedOpenFenceFastPath: Bool = false

    private var activeFence: OpenFence?
    private var prefixBlockCountBeforeFence: Int = 0

    mutating func reset() {
        rawMarkdown = ""
        blocks = []
        lastUpdateUsedOpenFenceFastPath = false
        activeFence = nil
        prefixBlockCountBeforeFence = 0
    }

    mutating func update(markdown: String) -> DiffResult {
        if let fence = activeFence,
           prefixBlockCountBeforeFence <= blocks.count,
           markdown.hasPrefix(fence.prefixThroughOpeningLine)
        {
            let suffix = String(markdown.dropFirst(fence.prefixThroughOpeningLine.count))
            if !suffix.contains("\r"),
               !Self.containsClosingFence(in: suffix, fenceChar: fence.fenceChar, fenceLength: fence.fenceLength)
            {
                let rawCode = suffix.hasSuffix("\n") ? String(suffix.dropLast()) : suffix
                let chunks = TranscriptMarkdown.chunkLines(
                    rawCode,
                    maxLines: TranscriptMarkdown.maxCodeLinesPerItem)
                var newBlocks = Array(blocks.prefix(prefixBlockCountBeforeFence))
                newBlocks.reserveCapacity(prefixBlockCountBeforeFence + chunks.count)
                for (idx, chunk) in chunks.enumerated() {
                    newBlocks.append(.codeBlock(
                        language: fence.language,
                        code: chunk,
                        fullCode: rawCode,
                        chunkIndex: idx,
                        totalChunks: chunks.count))
                }
                let common = Self.commonPrefixCount(old: blocks, new: newBlocks)
                rawMarkdown = markdown
                blocks = newBlocks
                activeFence = OpenFence(
                    prefixThroughOpeningLine: fence.prefixThroughOpeningLine,
                    fenceChar: fence.fenceChar,
                    fenceLength: fence.fenceLength,
                    language: fence.language,
                    body: rawCode)
                lastUpdateUsedOpenFenceFastPath = true
                return DiffResult(
                    commonPrefixCount: common,
                    newBlocks: newBlocks,
                    usedOpenFenceFastPath: true)
            }
        }

        let newBlocks = TranscriptMarkdown.parseBlocks(markdown)
        let common = Self.commonPrefixCount(old: blocks, new: newBlocks)
        rawMarkdown = markdown
        blocks = newBlocks
        lastUpdateUsedOpenFenceFastPath = false

        if let open = Self.detectTrailingOpenFence(in: markdown),
           !open.body.contains("\r"),
           let tailChunkCount = Self.trailingCodeBlockChunkCount(
               in: newBlocks,
               language: open.language,
               expectedFullCode: open.body)
        {
            activeFence = open
            prefixBlockCountBeforeFence = newBlocks.count - tailChunkCount
        } else {
            activeFence = nil
            prefixBlockCountBeforeFence = 0
        }

        return DiffResult(
            commonPrefixCount: common,
            newBlocks: newBlocks,
            usedOpenFenceFastPath: false)
    }

    static func commonPrefixCount(old: [MarkdownBlock], new: [MarkdownBlock]) -> Int {
        let limit = min(old.count, new.count)
        var i = 0
        while i < limit && blocksMatchForDiff(old[i], new[i]) {
            i += 1
        }
        return i
    }

    private static func blocksMatchForDiff(_ lhs: MarkdownBlock, _ rhs: MarkdownBlock) -> Bool {
        switch (lhs, rhs) {
        case (.codeBlock(let l1, let c1, _, let idx1, _, let in1), .codeBlock(let l2, let c2, _, let idx2, _, let in2)):
            return l1 == l2 && c1 == c2 && idx1 == idx2 && in1 == in2
        default:
            return lhs == rhs
        }
    }

    static func detectTrailingOpenFence(in markdown: String) -> OpenFence? {
        var openChar: Character?
        var openLen = 0
        var openLang: String?
        var openBodyStart: String.Index?

        var lineStart = markdown.startIndex
        while lineStart < markdown.endIndex {
            let lineEnd = markdown[lineStart...].firstIndex(of: "\n") ?? markdown.endIndex
            let line = markdown[lineStart..<lineEnd]
            let nextStart = lineEnd < markdown.endIndex ? markdown.index(after: lineEnd) : markdown.endIndex

            if let fc = openChar {
                if isClosingFenceLine(line, fenceChar: fc, fenceLength: openLen) {
                    openChar = nil
                    openLen = 0
                    openLang = nil
                    openBodyStart = nil
                }
            } else if let opened = parseOpeningFenceLine(line) {
                if lineEnd < markdown.endIndex {
                    openChar = opened.char
                    openLen = opened.length
                    openLang = opened.language
                    openBodyStart = nextStart
                }
            }

            lineStart = nextStart
        }

        guard let fc = openChar, let bodyStart = openBodyStart else { return nil }
        let prefix = String(markdown[..<bodyStart])
        let body = String(markdown[bodyStart...])
        return OpenFence(
            prefixThroughOpeningLine: prefix,
            fenceChar: fc,
            fenceLength: openLen,
            language: openLang,
            body: body.hasSuffix("\n") ? String(body.dropLast()) : body)
    }

    private static func containsClosingFence(in suffix: String, fenceChar: Character, fenceLength: Int) -> Bool {
        var lineStart = suffix.startIndex
        while lineStart < suffix.endIndex {
            let lineEnd = suffix[lineStart...].firstIndex(of: "\n") ?? suffix.endIndex
            if isClosingFenceLine(suffix[lineStart..<lineEnd], fenceChar: fenceChar, fenceLength: fenceLength) {
                return true
            }
            lineStart = lineEnd < suffix.endIndex ? suffix.index(after: lineEnd) : suffix.endIndex
        }
        return false
    }

    private static func parseOpeningFenceLine(_ line: Substring) -> (char: Character, length: Int, language: String?)? {
        guard let fc = line.first, fc == "`" || fc == "~" else { return nil }
        var idx = line.startIndex
        var count = 0
        while idx < line.endIndex && line[idx] == fc {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }

        let info = line[idx...].trimmingCharacters(in: .whitespacesAndNewlines)
        if fc == "`" && info.contains("`") { return nil }
        let langToken = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        let normalizedLang = (langToken?.isEmpty == false) ? langToken : nil
        return (fc, count, normalizedLang)
    }

    private static func isClosingFenceLine(_ line: Substring, fenceChar: Character, fenceLength: Int) -> Bool {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex && line[idx] == " " {
            leadingSpaces += 1
            if leadingSpaces > 3 { return false }
            idx = line.index(after: idx)
        }
        var count = 0
        while idx < line.endIndex && line[idx] == fenceChar {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= fenceLength else { return false }
        while idx < line.endIndex {
            let ch = line[idx]
            if ch != " " && ch != "\t" { return false }
            idx = line.index(after: idx)
        }
        return true
    }

    private static func trailingCodeBlockChunkCount(
        in blocks: [MarkdownBlock],
        language: String?,
        expectedFullCode: String
    ) -> Int? {
        guard case .codeBlock(let tailLang, _, let fullCode, let chunkIdx, let totalChunks, let tailIndent) = blocks.last,
              tailIndent == .none,
              tailLang == language,
              fullCode == expectedFullCode,
              chunkIdx == totalChunks - 1,
              totalChunks > 0,
              blocks.count >= totalChunks
        else { return nil }
        return totalChunks
    }
}

/// Settled-block stream replayer that drives `TranscriptDocumentView` at `1×` (regular)
/// or `4×` (accelerated) speed through the exact same reveal queue and conveyor glide used
/// for live sessions.
final class TranscriptStreamReplayer {
    enum Step: Equatable {
        case beginTurn(prompt: String, isSide: Bool)
        case settledMessage(id: String, markdown: String)
        case toolCall(name: String, detail: String, command: String, failed: Bool, exitCode: Int?, elapsed: Double?, id: Int)
        case finishTurn(PeekTurn.Status)
    }

    private weak var documentView: TranscriptDocumentView?
    private let steps: [Step]
    private var nextStepIndex = 0
    private var timer: Timer?
    private let speedMultiplier: Double
    private let stepInterval: TimeInterval
    private let onComplete: (() -> Void)?

    var isRunning: Bool { timer != nil }

    init(
        turns: [PeekTurn],
        documentView: TranscriptDocumentView,
        speedMultiplier: Double = 1.0,
        onComplete: (() -> Void)? = nil
    ) {
        self.documentView = documentView
        self.speedMultiplier = max(0.25, speedMultiplier)
        self.steps = Self.buildSteps(from: turns)
        // Natural cadence per settled block/tool call, scaled by speedMultiplier.
        self.stepInterval = max(0.03, 0.22 / self.speedMultiplier)
        self.onComplete = onComplete
    }

    deinit {
        stop()
    }

    static func buildSteps(from turns: [PeekTurn]) -> [Step] {
        var out: [Step] = []
        for turn in turns {
            out.append(.beginTurn(prompt: turn.prompt, isSide: turn.side))
            for block in turn.blocks {
                switch block {
                case .markdown(let blockID, let text, let toUser):
                    let mark = toUser ? Narration.toUserMarker : "-md-"
                    out.append(.settledMessage(id: "replay-turn-\(turn.id)\(mark)\(blockID)", markdown: text))
                case .steering(_, let text, _):
                    out.append(.beginTurn(prompt: text, isSide: false))
                case .tool(let call):
                    out.append(.toolCall(
                        name: call.name,
                        detail: call.detail,
                        command: call.command,
                        failed: call.failed,
                        exitCode: call.exitCode,
                        elapsed: call.elapsedSeconds,
                        id: call.id))
                }
            }
            out.append(.finishTurn(turn.status))
        }
        return out
    }

    func start() {
        stop()
        guard let documentView else { return }
        nextStepIndex = 0
        documentView.reveals.speedMultiplier = CGFloat(speedMultiplier)
        documentView.setItems([], pinToBottom: true)
        // Fire the first step immediately so replay begins without a blank beat.
        if !stepOnce() {
            onComplete?()
            return
        }
        let t = Timer(timeInterval: stepInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Keep a comfortable reveal queue depth while pinned at bottom (at most 3 queued
            // items ahead). When the user scrolls up, keep advancing so replay still completes.
            if self.documentView?.following.mode == .pinnedToBottom,
               (self.documentView?.reveals.pendingCount ?? 0) > 3
            {
                return
            }
            if !self.stepOnce() {
                if self.documentView?.following.mode == .pinnedToBottom,
                   self.documentView?.isStreamingAnimationActive == true
                {
                    return
                }
                self.stop()
                self.onComplete?()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        documentView?.reveals.speedMultiplier = 1.0
    }

    @discardableResult
    func stepOnce() -> Bool {
        guard let documentView, nextStepIndex < steps.count else {
            return false
        }
        let step = steps[nextStepIndex]
        nextStepIndex += 1
        switch step {
        case .beginTurn(let prompt, let isSide):
            documentView.beginStreamingTurn(prompt: prompt, isSide: isSide, forcePin: false)
        case .settledMessage(let id, let markdown):
            documentView.beginStreamingMessage(id: id)
            documentView.appendStreamingDelta(markdown)
            documentView.finishStreamingMessage()
        case .toolCall(let name, let detail, let command, let failed, let exitCode, let elapsed, let id):
            let call = PeekToolCall(
                id: id,
                name: name,
                detail: detail,
                failed: failed,
                elapsedSeconds: elapsed,
                command: command,
                exitCode: exitCode)
            documentView.appendStreamingToolCall(call)
        case .finishTurn(let status):
            documentView.finishStreamingTurn(status: status)
        }
        return nextStepIndex < steps.count
    }

    /// Run all steps synchronously (for headless unit tests and benchmarks).
    func runAllSynchronously() {
        documentView?.setItems([], pinToBottom: true)
        nextStepIndex = 0
        while stepOnce() {}
    }
}
