import SwiftUI

/// The plan's checklist beside the composer, shown and hidden by the strip's plan meter
/// (or Cmd+Shift+K) without opening the Session Inspector:
/// - a card docked in the gutter right of the transcript's reading column when the pane
///   is wide enough for one (`PCodePlanCardLayout`). It covers no prose, so it stays until
///   it is dismissed; only a wide row (code, a diff, a table) can run under it;
/// - else a popover on the meter, which goes away with the next click elsewhere.
/// Both are `PCodePlanListPanel`; its steps are `PCodePlanStepList`, which the inspector's
/// Plan section shares.
enum PCodePlanCardLayout {
    static let maxWidth: CGFloat = 300
    /// Narrower than this and a step's text wraps too often to scan.
    static let minWidth: CGFloat = 220
    /// Clear space between the reading column and the card.
    static let columnGap: CGFloat = 16
    /// Clears the transcript's scroller.
    static let trailingMargin: CGFloat = 16
    static let bottomMargin: CGFloat = 10
    static let topMargin: CGFloat = 10
    /// Header (30) + progress bar (2) + bar bottom padding (6) + list bottom padding (6).
    static let panelChromeHeight: CGFloat = 44
    static let popoverWidth: CGFloat = 300

    /// The card's width in a pane `paneWidth` wide whose prose column ends at `proseMaxX`,
    /// or nil when the gutter beside the column is too narrow for a card.
    static func cardWidth(paneWidth: CGFloat, proseMaxX: CGFloat) -> CGFloat? {
        let room = floor(paneWidth - proseMaxX - columnGap - trailingMargin)
        return room >= minWidth ? min(maxWidth, room) : nil
    }

    static func cardWidth(paneWidth: CGFloat, typography: PCodeTypographySnapshot) -> CGFloat? {
        let column = PCodeTranscriptDocumentView.columnMetrics(forAvailableWidth: paneWidth, typography: typography)
        return cardWidth(paneWidth: paneWidth, proseMaxX: column.originX + column.proseWidth)
    }

    /// Maximum step-list height for the gutter card inside a transcript region `transcriptHeight`
    /// tall: follows `PCodePlanProgress.listCap` while clamping to available space so a short pane
    /// never clips or pushes the composer tray.
    static func cardListMaxHeight(transcriptHeight: CGFloat) -> CGFloat {
        let cap = PCodePlanProgress.listCap(besideHeight: transcriptHeight)
        let available = max(0, floor(transcriptHeight - panelChromeHeight - bottomMargin - topMargin))
        return min(cap, available)
    }

    /// Toggle the checklist from the strip meter or Cmd+Shift+K.
    /// Closing a showing popover takes precedence so a click to hide never opens the card.
    static func toggle(pinned: inout Bool, popoverShown: inout Bool, cardFits: Bool) {
        if popoverShown {
            popoverShown = false
            return
        }
        if cardFits {
            pinned.toggle()
        } else {
            popoverShown = true
        }
    }

    /// Reconcile presentation when the pane crosses the wide/narrow card threshold: widening
    /// while the popover is open dismisses the popover and docks the card, avoiding a double display.
    static func reconcileForWidth(pinned: inout Bool, popoverShown: inout Bool, cardFits: Bool) {
        if cardFits && popoverShown {
            popoverShown = false
            pinned = true
        }
    }
}

/// Where the inspector draws the plan inline: pinned atop Activity, or first on the Files
/// viewer's page before the session's first edit (`PCodeSessionStartView`).
enum PCodeInlinePlanSurface: Hashable, Sendable {
    case activity
    case files

    var tab: PCodeInspectorTab {
        switch self {
        case .activity: return .activity
        case .files: return .files
        }
    }
}

/// One plan on screen at a time: while the inspector shows it inline, the composer's
/// floating card and popover step aside, and the plan shortcut works on the inline copy.
enum PCodePlanPlacement {
    /// The inline plan the reader can see, or nil: the inspector is open (and not hidden by
    /// `/btw`) on a tab whose plan is drawn.
    static func visibleInlineSurface(
        inspectorOpen: Bool,
        activeTab: PCodeInspectorTab,
        mounted: Set<PCodeInlinePlanSurface>
    ) -> PCodeInlinePlanSurface? {
        guard inspectorOpen else { return nil }
        return mounted.first { $0.tab == activeTab }
    }

    /// What the plan shortcut (or a click on the strip's plan meter) does.
    enum ToggleAction: Equatable {
        /// No inline plan in view: the card or popover as usual (`PCodePlanCardLayout.toggle`).
        case floating
        /// Open the inline plan's steps and draw the eye to them.
        case revealInline(PCodeInlinePlanSurface)
        /// Fold the inline plan back to its header: the toggle's "hide".
        case collapseInline
    }

    static func toggleAction(
        inline: PCodeInlinePlanSurface?,
        inlineExpanded: Bool,
        floatingShown: Bool
    ) -> ToggleAction {
        // Something floating is showing: hiding it comes first, as before.
        guard let inline, !floatingShown else { return .floating }
        switch inline {
        case .activity:
            return inlineExpanded ? .collapseInline : .revealInline(.activity)
        case .files:
            // The page has no folded state: bring the plan into view.
            return .revealInline(.files)
        }
    }

    /// Whether the composer's gutter card draws: pinned, with room, not already inline in
    /// the inspector, and not while the session's result is showing the same steps.
    static func showsFloatingCard(
        pinned: Bool,
        cardFits: Bool,
        hasPlan: Bool,
        inlineVisible: Bool,
        resultShowsPlan: Bool = false
    ) -> Bool {
        pinned && cardFits && hasPlan && !inlineVisible && !resultShowsPlan
    }
}

/// The accent wash an inline plan shows for a moment when the plan shortcut lands on it.
struct PCodePlanRevealHighlight: View {
    let isOn: Bool
    var cornerRadius: CGFloat = 0

    static let holdSeconds = 0.9

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.accentColor.opacity(isOn ? 0.10 : 0))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(isOn ? 0.55 : 0), lineWidth: 1.5))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @MainActor
    static func flash(_ isOn: Binding<Bool>, reduceMotion: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { isOn.wrappedValue = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + holdSeconds) {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.45)) { isOn.wrappedValue = false }
        }
    }
}

private struct PCodePlanTurnRunningKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the plan's session has a turn running. A turn can end with a step still
    /// `in_progress` (the model stopped to ask the reader), so the step spins only while
    /// this is true; idle, it shows a still marker. Set it wherever plan steps are shown.
    var pcodePlanTurnRunning: Bool {
        get { self[PCodePlanTurnRunningKey.self] }
        set { self[PCodePlanTurnRunningKey.self] = newValue }
    }
}

/// The plan's steps, as tall as they are up to `maxHeight` and scrolling inside past it,
/// with the step in flight kept in view.
struct PCodePlanStepList: View {
    let items: [PCodePlanItem]
    let maxHeight: CGFloat
    /// Lines a step's text may take: one in the inspector's dense list, two in the card,
    /// which is narrower and has nothing else to show.
    var lineLimit = 1

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The rows' measured height; nil until laid out, when one line each is the estimate.
    @State private var contentHeight: CGFloat?

    var body: some View {
        let rows = PCodePlanProgress.rows(items)
        let focusID = PCodePlanProgress.focusStepID(items)
        let natural = contentHeight ?? CGFloat(rows.count) * PCodePlanProgress.sectionRowHeight
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                PCodePlanStepRows(items: items, lineLimit: lineLimit)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                        let firstMeasure = contentHeight == nil
                        contentHeight = newHeight
                        if firstMeasure && newHeight > maxHeight {
                            DispatchQueue.main.async {
                                reveal(focusID, in: rows, with: proxy, animated: false)
                            }
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(natural, maxHeight))
            .onAppear { reveal(focusID, in: rows, with: proxy, animated: false) }
            .onChange(of: focusID) { _, id in reveal(id, in: rows, with: proxy, animated: true) }
        }
    }

    private func reveal(
        _ id: String?, in rows: [(item: PCodePlanItem, depth: Int)], with proxy: ScrollViewProxy, animated: Bool
    ) {
        guard let id, !id.isEmpty, rows.contains(where: { $0.item.id == id }) else { return }
        if animated {
            withAnimation(PCodeMotion.scroll(reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }
}

/// The plan's steps at their full height, one row each, tagged with their step id for a
/// scroller around them. `PCodePlanStepList` is these in a capped scroller; a page that
/// scrolls by itself (the Files tab's start page) shows them bare.
struct PCodePlanStepRows: View {
    let items: [PCodePlanItem]
    /// Lines a step's text may take.
    var lineLimit = 1

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pcodePlanTurnRunning) private var turnRunning

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let rows = PCodePlanProgress.rows(items)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                stepRow(row.item, depth: row.depth)
                    .id(Self.rowID(row.item, index: index))
            }
        }
    }

    /// Step ids come from the model; an empty or repeated one still needs its own row id.
    private static func rowID(_ item: PCodePlanItem, index: Int) -> String {
        item.id.isEmpty ? "row-\(index)" : item.id
    }

    private func stepRow(_ item: PCodePlanItem, depth: Int) -> some View {
        let status = PCodePlanProgress.Status(item.status)
        let running = status == .inProgress
        // Top-aligned when wrapping so a multi-line step keeps its icon beside its first line;
        // centered on 1-line inspector rows so the icon, text, and Blocked badge share one baseline.
        return HStack(alignment: lineLimit > 1 ? .top : .center, spacing: 7) {
            statusIcon(status)
                .frame(width: 14, height: 14)

            Text(PCodePlanProgress.title(item))
                .cardFont(.body, weight: running ? .medium : .regular,
                          outside: .system(size: 11.5, weight: running ? .medium : .regular))
                .foregroundStyle(status.isSettled ? Color.secondary.opacity(0.75) : Color.primary)
                .strikethrough(status == .cancelled, color: .secondary.opacity(0.6))
                .lineLimit(lineLimit)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if status == .blocked {
                Text("Blocked")
                    .cardFont(.caption, weight: .medium, outside: .system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.orange)
            }
        }
        .padding(.leading, CGFloat(depth) * 14 + 4)
        .padding(.trailing, 6)
        .padding(.vertical, lineLimit > 1 ? 5 : 0)
        .frame(minHeight: PCodePlanProgress.sectionRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(running ? Color.accentColor.opacity(isDark ? 0.16 : 0.10) : .clear)
        )
        .help(item.content)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(PCodePlanProgress.title(item)), \(status.label)")
    }

    @ViewBuilder
    private func statusIcon(_ status: PCodePlanProgress.Status) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .cardFont(.detail, outside: .system(size: 10.5, weight: .regular))
                .foregroundStyle(.tertiary)
        case .inProgress where turnRunning:
            PCodeRunningDot()
                .frame(width: 13, height: 13)
        case .inProgress:
            // Left in progress by a turn that has ended: the current step, not moving.
            Image(systemName: "circle.inset.filled")
                .cardFont(.body, outside: .system(size: 11))
                .foregroundStyle(Color.accentColor.opacity(0.85))
                .help("Current step (paused until the next turn)")
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .cardFont(.body, outside: .system(size: 11))
                .foregroundStyle(Color.green.opacity(isDark ? 0.75 : 0.8))
        case .cancelled:
            Image(systemName: "minus.circle")
                .cardFont(.detail, outside: .system(size: 10.5))
                .foregroundStyle(.tertiary)
        case .blocked:
            Image(systemName: "exclamationmark.circle.fill")
                .cardFont(.body, outside: .system(size: 11))
                .foregroundStyle(.orange)
        }
    }
}

/// `Plan`, the count, the progress bar and the steps: what the popover shows, and the
/// card inside its chrome.
struct PCodePlanListPanel: View {
    let items: [PCodePlanItem]
    let maxListHeight: CGFloat
    /// The card's close button; nil in the popover, which a click elsewhere closes.
    var onClose: (() -> Void)?

    @State private var closeHovered = false

    var body: some View {
        let complete = PCodePlanProgress.isComplete(items)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Plan")
                    .cardFont(.body, weight: .semibold, outside: .system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 6)

                if complete {
                    Image(systemName: "checkmark")
                        .cardFont(.caption, weight: .bold, outside: .system(size: 9, weight: .bold))
                        .foregroundStyle(Color.green.opacity(0.9))
                        .accessibilityHidden(true)
                }
                Text(PCodePlanProgress.countLabel(items))
                    .cardFont(.detail, weight: .medium, outside: .system(size: 10.5, weight: .medium).monospacedDigit()).monospacedDigit()
                    .foregroundStyle(.secondary)

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .cardFont(.caption, weight: .bold, outside: .system(size: 8, weight: .bold))
                            .foregroundStyle(closeHovered ? .primary : .tertiary)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Color.primary.opacity(closeHovered ? 0.08 : 0)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { closeHovered = $0 }
                    .help(PCodeShortcutAction.togglePlan.help("Hide plan"))
                    .accessibilityLabel("Hide plan")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, onClose == nil ? 12 : 8)
            .frame(height: 30)

            PCodePlanProgressBar(
                fraction: PCodePlanProgress.fraction(items) ?? 0,
                tint: complete ? Color.green.opacity(0.9) : .accentColor)
                .frame(height: 2)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .accessibilityHidden(true)

            PCodePlanStepList(items: items, maxHeight: maxListHeight, lineLimit: 2)
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Plan")
    }
}
