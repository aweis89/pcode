import SwiftUI

/// How much the row above the editor spells out, widest first. Its pills keep their
/// natural width, so a row wider than the card used to push past both of its edges.
/// Each step gives up the least important detail, and nothing goes out of reach: what
/// leaves the row moves to its overflow menu.
///
/// - `full`: every control with its label.
/// - `compact`: access, agents, jobs, Side, Thinking and effort shrink to a symbol and a count.
/// - `tight`: Thinking, an idle Side and healthy MCP servers move into the overflow menu,
///   and the model drops its provider and paired worker.
/// - `minimal`: jobs and context go there too, unless they need attention, and the model's
///   name may truncate. Model, effort, access, agents, plan and Stop always stay.
enum PCodeComposerStripDensity: Int, CaseIterable, Comparable {
    case full
    case compact
    case tight
    case minimal

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Secondary pills carry words, not just a symbol and a count.
    var showsLabels: Bool { self == .full }
    var showsProvider: Bool { self < .tight }
    var hasOverflow: Bool { self >= .tight }
    var showsThinking: Bool { !hasOverflow }

    func showsMCP(needsAttention: Bool) -> Bool { !hasOverflow || needsAttention }
    func showsSide(active: Bool) -> Bool { !hasOverflow || active }
    func showsJobs(failed: Bool) -> Bool { self < .minimal || failed }

    /// A window filling up is worth its room; a quiet one is a detail.
    func showsContext(fill: Double?) -> Bool { self < .minimal || (fill ?? 0) >= 0.75 }

    /// The widest the model's name asks for before the row gives up something else.
    var modelNameCap: CGFloat {
        switch self {
        case .full: 320
        case .compact: 220
        case .tight: 170
        case .minimal: 120
        }
    }

    /// The same for free text (what a worker is doing, a cache note), which truncates well.
    var textCap: CGFloat { showsLabels ? 150 : 60 }
}

private struct PCodeComposerStripDensityKey: EnvironmentKey {
    static let defaultValue = PCodeComposerStripDensity.full
}

extension EnvironmentValues {
    var pcodeStripDensity: PCodeComposerStripDensity {
        get { self[PCodeComposerStripDensityKey.self] }
        set { self[PCodeComposerStripDensityKey.self] = newValue }
    }
}

/// Hands the row's density to a control built inline, outside a view of its own.
struct PCodeStripDensityReader<Content: View>: View {
    @ViewBuilder let content: (PCodeComposerStripDensity) -> Content
    @Environment(\.pcodeStripDensity) private var density

    var body: some View { content(density) }
}

private struct PCodeStripMeasuringKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True in the copy of the row that only measures: it must not present anything.
    var pcodeStripMeasuring: Bool {
        get { self[PCodeStripMeasuringKey.self] }
        set { self[PCodeStripMeasuringKey.self] = newValue }
    }
}

private struct PCodeFittingDensityKey: PreferenceKey {
    static let defaultValue = PCodeComposerStripDensity.full

    static func reduce(value: inout PCodeComposerStripDensity, nextValue: () -> PCodeComposerStripDensity) {
        value = max(value, nextValue())
    }
}

/// The row at the widest density that fits.
///
/// A hidden copy picks the density and the visible row only reads it, so its controls keep
/// their identity: a popover open on one survives the row getting tighter or wider.
///
/// State that changes the row's width must live outside `row`. The copies don't share it,
/// so the measurement would be of a different row.
struct PCodeComposerStripFit<Row: View>: View {
    @ViewBuilder let row: () -> Row
    @State private var density = PCodeComposerStripDensity.full

    var body: some View {
        VStack(spacing: 0) {
            // As wide as the room there is, even when the row below asks for more.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 0)
                .overlay {
                    ViewThatFits(in: .horizontal) {
                        candidate(.full)
                        candidate(.compact)
                        candidate(.tight)
                        candidate(.minimal)
                    }
                    .environment(\.pcodeStripMeasuring, true)
                    .hidden()
                    .disabled(true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .onPreferenceChange(PCodeFittingDensityKey.self) { fitting in
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { density = fitting }
                }
            row().environment(\.pcodeStripDensity, density)
        }
    }

    private func candidate(_ density: PCodeComposerStripDensity) -> some View {
        row()
            .environment(\.pcodeStripDensity, density)
            .preference(key: PCodeFittingDensityKey.self, value: density)
    }
}

/// Caps the width a truncating view asks for when nothing is proposed, which is how
/// `ViewThatFits` measures. Without it one long name costs the row every other label.
struct PCodeCappedIdealWidth: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        guard proposal.width == nil else { return view.sizeThatFits(proposal) }
        let ideal = view.sizeThatFits(proposal)
        guard ideal.width > cap else { return ideal }
        return CGSize(width: cap, height: view.sizeThatFits(.init(width: cap, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension View {
    func pcodeIdealWidth(atMost cap: CGFloat) -> some View {
        PCodeCappedIdealWidth(cap: cap) { self }
    }
}
