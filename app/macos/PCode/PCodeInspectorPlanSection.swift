import SwiftUI

/// The session's plan, pinned at the top of the Activity tab: a clean header (`Plan`,
/// `3/6`, and a progress bar) over the full checklist (`PCodePlanStepList`, which the
/// composer's plan card shares).
///
/// The list is capped (`PCodePlanProgress.listCap`) and scrolls inside, with the step
/// in flight kept in view, so a long plan never pushes the agents and commands away.
struct PCodeInspectorPlanSection: View {
    @ObservedObject var state: PCodeInspectorState
    @ObservedObject var session: PCodeComposerSession
    /// The Activity tab's height, which the list's cap is a share of.
    let tabHeight: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var headerHovered = false
    /// Lit briefly when the plan shortcut points here instead of floating a second copy.
    @State private var highlighted = false

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let items = session.state.plan
        if PCodePlanProgress.isVisible(items) {
            VStack(spacing: 0) {
                header(items)
                PCodePlanProgressBar(
                    fraction: PCodePlanProgress.fraction(items) ?? 0,
                    tint: PCodePlanProgress.isComplete(items) ? Color.green.opacity(0.9) : .accentColor)
                    .frame(height: 2)
                    .padding(.horizontal, 10)
                    .padding(.bottom, state.isPlanExpanded ? 4 : 8)
                    .accessibilityHidden(true)
                if state.isPlanExpanded {
                    PCodePlanStepList(
                        items: items,
                        maxHeight: PCodePlanProgress.listCap(besideHeight: tabHeight))
                        .environment(\.pcodePlanTurnRunning, session.state.hasActiveTurn)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                        .transition(.opacity)
                }
                Divider().opacity(0.6)
            }
            .background(Color.primary.opacity(isDark ? 0.03 : 0.025))
            .overlay(PCodePlanRevealHighlight(isOn: highlighted))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Plan")
            .onAppear { state.setPlanSurface(.activity, mounted: true) }
            .onDisappear { state.setPlanSurface(.activity, mounted: false) }
            .onChange(of: state.planRevealToken) { _, _ in
                PCodePlanRevealHighlight.flash($highlighted, reduceMotion: reduceMotion)
            }
        }
    }

    // MARK: - Header

    private func header(_ items: [PCodePlanItem]) -> some View {
        let complete = PCodePlanProgress.isComplete(items)
        return Button {
            withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) { state.isPlanExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(state.isPlanExpanded ? 90 : 0))
                    .frame(width: 10)

                Text("Plan")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 6)

                if complete {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.green.opacity(0.9))
                        .accessibilityHidden(true)
                }
                Text(PCodePlanProgress.countLabel(items))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 10)
            .padding(.trailing, 10)
            .frame(height: 30)
            .background(Color.primary.opacity(headerHovered ? 0.03 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { headerHovered = $0 }
        .help(state.isPlanExpanded ? "" : (PCodePlanProgress.headline(items) ?? ""))
        .accessibilityLabel(PCodeTaskStripSummary.accessibilityLabel(items))
        .accessibilityValue(state.isPlanExpanded ? "expanded" : "collapsed")
        .accessibilityHint(state.isPlanExpanded ? "Hides the steps" : "Shows the steps")
    }
}
