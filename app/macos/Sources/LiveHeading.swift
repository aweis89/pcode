import AppKit
import SwiftUI

/// The live heading of a running turn, which says what is happening now: the spinner on a line
/// of its own, and under it the phase and the counts.
///
/// It heads the work in progress, right after the last text and above the running calls, so
/// what changes is below it: calls fold in under it and it stays where it is. It is the first
/// group of that work when there is one, whose counts it shows, and a row of its own until
/// then. While text streams there is none, since the text is what is live. Calls that don't
/// fold (grouping is off) would push it off screen, so there it comes last instead.
enum LiveHeading {
    /// The heading's own row, while the work in progress has no group to head it.
    static let rowID = "live-heading"

    /// The spinner's line, over the line of text a settled row has.
    static let spinnerLineHeight: CGFloat = 26
    static let height: CGFloat = spinnerLineHeight + ToolRowHeader.height

    static func isOwnRow(_ item: TranscriptItem) -> Bool { item.id == rowID }

    /// Make a row of `rows` the heading, returning its ID; nil while a thought streams, or
    /// with nothing said yet. `folds` is whether finished calls fold into groups.
    static func place(in rows: inout [TranscriptItem], folds: Bool) -> String? {
        guard !rows.isEmpty else { return nil }
        var start = rows.count
        while folds, start > 0, isWork(rows[start - 1]) { start -= 1 }
        guard start < rows.count else {
            if rows.last?.isStreamingThought == true { return nil }
            rows.append(ownRow(spacingAfter: spacingAfter(isLast: true)))
            return rowID
        }
        if case .toolGroup(var group) = rows[start].payload, group.sectionTitle == nil {
            group.isLiveHeading = true
            rows[start] = rows[start].withPayload(.toolGroup(group))
            return rows[start].id
        }
        rows.insert(ownRow(spacingAfter: spacingAfter(isLast: false)), at: start)
        return rowID
    }

    /// The first of the rows shown a level under the heading at `headingID`; all after it are
    /// too. An open heading's own rows are nested in it already, so they come before.
    static func firstWorkID(under headingID: String?, in rows: [TranscriptItem]) -> String? {
        guard let headingID, let heading = rows.lastIndex(where: { $0.id == headingID }) else { return nil }
        return rows[(heading + 1)...].first { $0.depth == 0 }?.id
    }

    /// Whether a call of the work in progress shows a running clock.
    static func hasRunningCall(in rows: [TranscriptItem]) -> Bool {
        rows.reversed().prefix { isWork($0) }.contains {
            if case .tool(let call, _) = $0.payload { return call.isRunning && call.startedAt != nil }
            return false
        }
    }

    /// Flush with the work under it, like the rows of a list: the first group takes the
    /// heading's place without moving what follows.
    static func spacingAfter(isLast: Bool) -> CGFloat { isLast ? 6 : 0 }

    private static func ownRow(spacingAfter: CGFloat) -> TranscriptItem {
        var group = ToolGroupPayload(entries: [], isExpanded: false)
        group.isLiveHeading = true
        return TranscriptItem(id: rowID, payload: .toolGroup(group), spacingAfter: spacingAfter)
    }

    /// Whether `item` belongs to the work in progress if nothing but work follows it. Text and
    /// what stands for it (a folded step, a dimmed note) end the work above.
    private static func isWork(_ item: TranscriptItem) -> Bool {
        guard item.depth == 0 else { return true }
        switch item.payload {
        case .tool, .diff: return true
        case .toolGroup(let group): return group.turnWork == nil && group.section == nil
        case .note(_, let tone): return tone.isHeading
        default: return false
        }
    }
}

/// Whether the reader can see the pane's live heading, for what stands in for it elsewhere.
final class LiveHeadingSight: ObservableObject {
    @Published private(set) var isInView = false

    @MainActor func update(_ inView: Bool) { if isInView != inView { isInView = inView } }
}

/// What the document tells the heading about the row it stands on.
@MainActor
final class LiveHeadingModel: ObservableObject {
    struct Row: Equatable {
        /// The group's counts, empty for the heading's own row.
        var summary = ""
        var canExpand = false
        var isExpanded = false
        /// A call below shows its own clock, so the phase needs none.
        var hasRunningCall = false
    }

    struct Style: Equatable {
        var font: NSFont
        var clockSize: CGFloat { min(font.pointSize, Typography.secondarySize) }
        var phase: NSColor
        var clock: NSColor
        var summary: NSColor
        var separator: NSColor
        var isDark: Bool
        var palette: AppPalette

        init(typography: TypographySnapshot, theme: TranscriptTheme) {
            font = ToolRowHeader.labelFont(typography)
            phase = ToolRowHeader.primaryColor(theme, running: true)
            clock = ToolRowHeader.primaryColor(theme)
            summary = ToolRowHeader.secondaryColor(theme)
            separator = ToolRowHeader.separatorColor(theme)
            isDark = theme.isDark
            palette = theme.palette
        }
    }

    /// Nil while there is no heading.
    @Published private(set) var row: Row?
    @Published private(set) var style: Style
    @Published private(set) var isHovered = false

    /// Where the line of text ends, from the row's left edge. Not published: the row below
    /// reads it when it lights up.
    var contentWidth: CGFloat = 0 {
        didSet { if abs(contentWidth - oldValue) > 0.5 { onContentWidthChange?() } }
    }
    var onContentWidthChange: (() -> Void)?
    /// The line moved to another row, or came or went.
    var onPlaced: (() -> Void)?
    /// The phase the line shows, for the row's spoken label.
    var spokenPhase: (() -> String)?

    init(style: Style) { self.style = style }

    func show(_ row: Row?) { if self.row != row { self.row = row } }
    func restyle(_ style: Style) { if self.style != style { self.style = style } }
    func hover(_ hovered: Bool) { if isHovered != hovered { isHovered = hovered } }
}

/// The heading's two lines, both on the prose's edge: the spinner, then the phase and the counts
/// of the work so far. It is one view for the whole turn, drawn over whichever row it heads, so
/// the spinner never restarts.
struct LiveHeadingView: View {
    @ObservedObject var session: ComposerSession
    @ObservedObject var model: LiveHeadingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How long the phase takes to go. What replaces it waits that long, so the two are never
    /// drawn over each other.
    static let leaveDuration: TimeInterval = 0.1

    private var leavesFirst: AnyTransition {
        // An animation of its own would run with reduced motion too.
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity,
            removal: .opacity.animation(.easeOut(duration: Motion.scaled(Self.leaveDuration))))
    }

    private var phaseTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 4))
                .animation(.smooth(duration: Motion.scaled(0.2)).delay(Motion.scaled(Self.leaveDuration * 0.6))),
            removal: .opacity.combined(with: .offset(y: -4))
                .animation(.easeOut(duration: Motion.scaled(Self.leaveDuration))))
    }

    private static let chevronGap: CGFloat = 4
    /// Kept clear after the line for the row's highlight and its hover button.
    private static let trailingRoom: CGFloat =
        ToolRowHeader.hugTrailingPad + ToolRowHeader.controlsWidth(count: 1) + ToolRowHeader.trailingInset

    /// The width there is for the line, 0 until it is laid out.
    @State private var availableWidth: CGFloat = 0

    /// The phase's width, known up front so that what follows it slides rather than jumps. A
    /// phase too long for the line ends in an ellipsis and leaves room for the clock.
    private var phaseWidth: CGFloat {
        let full = ceil((phase as NSString).size(withAttributes: [.font: model.style.font]).width) + 1
        guard availableWidth > 0 else { return full }
        let clock: CGFloat = session.quietSince == nil ? 60 : 150
        let chevron = model.row?.canExpand == true ? Self.chevronGap + ToolRowHeader.chevronSize : 0
        return min(full, max(40, availableWidth - ToolRowHeader.glyphX - Self.trailingRoom - clock - chevron))
    }

    private var phase: String { Self.phase(of: session) }

    static func phase(of session: ComposerSession) -> String {
        let phase = session.composerStatus.phase
        return phase.isEmpty ? "Working" : phase
    }

    var body: some View {
        let style = model.style
        VStack(alignment: .leading, spacing: 0) {
            if let row = model.row {
                spinnerLine
                    // The rest of its line keeps the highlight under it clear of the spinner.
                    .frame(height: LiveHeading.spinnerLineHeight - 3)
                    .padding(.bottom, 3)
                    .padding(.leading, ToolRowHeader.glyphX)
                    .transition(leavesFirst)
                line(row)
                    .frame(height: ToolRowHeader.height)
                    .transition(leavesFirst)
            }
        }
        // Never wider than its host, which would centre it and push the spinner off the left.
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { availableWidth = $0 }
        .animation(reduceMotion ? nil : .smooth(duration: Motion.scaled(0.28)), value: model.row)
        .animation(reduceMotion ? nil : .smooth(duration: Motion.scaled(0.28)), value: phase)
        .environment(\.colorScheme, style.isDark ? .dark : .light)
        .pcodePalette(style.palette)
        .accessibilityElement(children: .combine)
    }

    /// The spinner, and how long the turn has run: since the reader's message.
    private var spinnerLine: some View {
        HStack(spacing: 6) {
            StripActivityIndicator(
                phase: phase, primary: .pcodeRunning, secondary: .pcodeRunningTrail,
                isLight: !model.style.isDark, phaseStabilized: true)
            if let startedAt = session.turnStartedAt {
                LiveClockLabel(startedAt: startedAt, fontSize: model.style.clockSize, color: model.style.clock) { ComposerStatus.liveClock($0) }
                    .transition(.opacity)
            }
        }
    }

    /// When the phase began, if that says more than the turn's own clock over it.
    static func phaseClockStart(phase: Date?, turn: Date?) -> Date? {
        guard let phase, let turn else { return phase }
        return phase.timeIntervalSince(turn) < 2 ? nil : phase
    }

    /// The line of text. It starts where the prose does, so its chevron comes last.
    private func line(_ row: LiveHeadingModel.Row) -> some View {
        HStack(spacing: 0) {
            status(row)
                .layoutPriority(1)
            if !row.summary.isEmpty {
                counts(row.summary)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: -6)), removal: leavesFirst))
            }
            if row.canExpand {
                chevron(row)
                    .layoutPriority(1)
                    .transition(leavesFirst)
            }
        }
        .padding(.leading, ToolRowHeader.glyphX)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { model.contentWidth = $0 }
        .padding(.trailing, Self.trailingRoom)
    }

    /// Shown while the pointer is on the line or its work is open. Its room is always kept, so
    /// the highlight doesn't grow under the pointer.
    private func chevron(_ row: LiveHeadingModel.Row) -> some View {
        let isShown = model.isHovered || row.isExpanded
        return Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Color(nsColor: model.style.phase).opacity(0.8))
            .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
            .frame(width: ToolRowHeader.chevronSize, height: ToolRowHeader.chevronSize)
            .padding(.leading, Self.chevronGap)
            .opacity(isShown ? 1 : 0)
            .animation(Motion.micro(reduceMotion: reduceMotion), value: isShown)
    }

    private func status(_ row: LiveHeadingModel.Row) -> some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                PhaseText(
                    text: phase, font: model.style.font, color: Color(nsColor: model.style.phase),
                    isLight: !model.style.isDark)
                    .frame(width: phaseWidth, alignment: .leading)
                    .id(phase)
                    .transition(phaseTransition)
            }
            .frame(minWidth: 0, maxWidth: phaseWidth, alignment: .leading)
            // Cut off where the counts start, which slide over a longer phase as it goes. With
            // none, a longer phase has room to show whole at once.
            .padding(.trailing, row.summary.isEmpty ? 200 : 0)
            .padding(.vertical, 4)
            .clipped()
            .padding(.vertical, -4)
            .padding(.trailing, row.summary.isEmpty ? -200 : 0)
            if let quietSince = session.quietSince {
                // Silence says more than how long the phase has lasted, so it takes its place.
                LiveClockLabel(startedAt: quietSince, fontSize: model.style.clockSize) { "  No updates for \(ComposerStatus.liveClock($0))" }
            } else if !row.hasRunningCall, session.state.promptKind == "user",
                      let startedAt = Self.phaseClockStart(phase: session.phaseStartedAt, turn: session.turnStartedAt) {
                // Work pcode started itself has one phase, its name, for the whole turn.
                LiveClockLabel(startedAt: startedAt, fontSize: model.style.clockSize) { ComposerStatus.phaseClock($0).map { "  \($0)" } }
            }
        }
    }

    private func counts(_ summary: String) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: "  ·  ").foregroundStyle(Color(nsColor: model.style.separator))
            Text(verbatim: summary)
                .foregroundStyle(Color(nsColor: model.style.summary))
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        .font(Font(model.style.font))
        .lineLimit(1)
        .truncationMode(.tail)
        // Rolling digits jump to a new place at once unless their group is what moves.
        .geometryGroup()
    }
}

extension CALayer {
    static let rowArrivalKey = "pcode.row.arrival"
    static let rowShiftKey = "pcode.row.shift"

    /// Bring in a one-line row that just started. With Reduce Motion it only fades.
    func playRowArrival(reduceMotion: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.scaled(Motion.rowArrivalFadeDuration)
        fade.timingFunction = Motion.easeOut
        let arrival = CAAnimationGroup()
        arrival.animations = [fade]
        if !reduceMotion {
            // The row's contents rise, not the row, which may be gliding to its place meanwhile.
            let rise = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
            rise.fromValue = Motion.rowArrivalRise
            rise.toValue = 0
            rise.duration = Motion.scaled(Motion.rowArrivalDuration)
            rise.timingFunction = Motion.easeOutCubic
            arrival.animations?.append(rise)
        }
        arrival.duration = Motion.scaled(Motion.rowArrivalDuration)
        // Set, so that a view taking the row over (`replaceItem`) can go on from here.
        arrival.beginTime = convertTime(CACurrentMediaTime(), from: nil)
        add(arrival, forKey: Self.rowArrivalKey)
    }

    /// Slide a transcript row, or the heading over one, to its new place from `shift` points
    /// away. Shifts of `limit` or more jump.
    func glideRow(from shift: CGFloat, limit: CGFloat, _ motion: Motion.Glide) {
        guard abs(shift) > 1, abs(shift) < limit else {
            // A row that now stays put must not keep sliding toward a stale target.
            return removeAnimation(forKey: Self.rowShiftKey)
        }
        let glide = CABasicAnimation(keyPath: "transform.translation.y")
        glide.fromValue = shift
        glide.toValue = 0
        glide.duration = motion.duration
        glide.timingFunction = motion.timing
        // Set, so that a row arriving below can join in part way (`followGlide`).
        glide.beginTime = convertTime(CACurrentMediaTime(), from: nil)
        add(glide, forKey: Self.rowShiftKey)
    }

    /// A row that just came in under one still sliding into place keeps its distance from it.
    func followGlide(of above: CALayer) {
        guard let glide = above.animation(forKey: Self.rowShiftKey) else { return }
        add(glide, forKey: Self.rowShiftKey)
    }

    /// Slide a row that stepped in or out as the live heading over it came or went.
    func stepRow(from shift: CGFloat, _ motion: Motion.Glide) {
        guard abs(shift) == TranscriptItem.depthIndent else { return }
        let step = CABasicAnimation(keyPath: "transform.translation.x")
        step.fromValue = shift
        step.toValue = 0
        step.duration = motion.duration
        step.timingFunction = motion.timing
        add(step, forKey: "pcode.row.step")
    }
}

/// The heading's host. Clicks and hovers go to the row it is drawn over.
final class LiveHeadingHost: NSHostingView<AnyView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Whether the model's text is arriving. Once it has been quiet for `pause` it no longer is,
/// though its message may not be over: a model can write its next call for a long time.
@MainActor
final class TextFlow {
    static let pause: TimeInterval = 0.9

    private(set) var isFlowing = false
    private var check: DispatchWorkItem?
    /// Called once the text has been quiet for a while; false asks again a little later.
    private let wentQuiet: () -> Bool

    init(wentQuiet: @escaping () -> Bool) { self.wentQuiet = wentQuiet }

    func arrived() {
        isFlowing = true
        checkLater(after: Self.pause)
    }

    func stop() {
        isFlowing = false
        check?.cancel()
        check = nil
    }

    private func checkLater(after delay: TimeInterval) {
        check?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isFlowing else { return }
            if !self.wentQuiet() { self.checkLater(after: 0.25) }
        }
        check = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// A clock in the live heading or the Stop button, ticking without redrawing what is around it.
struct LiveClockLabel: View {
    let startedAt: Date
    var fontSize: CGFloat = Typography.secondarySize
    var weight: NSFont.Weight = .regular
    var color: NSColor = .secondaryLabelColor
    let text: (TimeInterval) -> String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        AppKitElapsedLabel(
            startedAt: startedAt, minWidth: 0, alignment: .left, isLightOverride: scheme == .light
        ) { elapsed in
            text(elapsed).map {
                ElapsedLabelStyle(text: $0, fontSize: fontSize, weight: weight, color: color)
            }
        }
        .fixedSize()
    }
}
