import SwiftUI

/// How much the row above the editor spells out, widest first. Its pills keep their
/// natural width, so a row wider than the card used to push past both of its edges.
/// Each step gives up the least important detail, and nothing goes out of reach: what
/// leaves the row moves to its overflow menu.
///
/// - `full`: every control with its label.
/// - `compact`: agents, jobs, Side, Thinking and effort shrink to a symbol and a count.
/// - `tight`: Thinking, an idle Side and healthy MCP servers move into the overflow menu,
///   and the model drops its provider and paired worker.
/// - `minimal`: jobs, agents and context go there too, unless they need attention, and the
///   model's name may truncate. Model, effort, access, plan and Stop always stay.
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
    func showsAgents(waiting: Bool) -> Bool { self < .minimal || waiting }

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

/// The row at the widest density that fits.
///
/// State that changes the row's width must live outside `row`: each density is its own
/// view, so a candidate that isn't on screen never sees an update made in `onAppear`,
/// measures too narrow, and the choice could flip back and forth.
struct PCodeComposerStripFit<Row: View>: View {
    @ViewBuilder let row: () -> Row

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row().environment(\.pcodeStripDensity, .full)
            row().environment(\.pcodeStripDensity, .compact)
            row().environment(\.pcodeStripDensity, .tight)
            row().environment(\.pcodeStripDensity, .minimal)
        }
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
