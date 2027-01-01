import SwiftUI

/// The session's plan, pinned at the top of the Activity tab: a clean header (`Plan`,
/// `3/6`, and a progress bar) over the full checklist (`PlanStepList`, which the
/// plan drawer shares).
///
/// The list is capped (`PlanProgress.listCap`) and scrolls inside, with the step
/// in flight kept in view, so a long plan never pushes the agents and commands away.
struct InspectorPlanSection: View {
    @ObservedObject var state: InspectorState
    @ObservedObject var session: ComposerSession
    /// The Activity tab's height, which the list's cap is a share of.
    let tabHeight: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var headerHovered = false
    @State private var interacting = false
    /// Lit briefly when the plan shortcut points here instead of floating a second copy.
    @State private var highlighted = false

    var body: some View {
        let items = session.state.plan
        if PlanProgress.isVisible(items) {
            VStack(spacing: 0) {
                header(items)
                Group {
                    if state.isPlanExpanded {
                        PlanStepList(
                            items: items,
                            maxHeight: PlanProgress.listCap(besideHeight: tabHeight))
                    } else if let current = items.first(where: { $0.status == "in_progress" }) {
                        PlanStepRows(items: [current])
                    }
                }
                .environment(\.pcodePlanTurnRunning, session.state.hasActiveTurn)
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
                .transition(.opacity)
                Divider().opacity(0.6)
            }
            .overlay(PlanRevealHighlight(isOn: highlighted))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Plan")
            .onAppear {
                state.updatePlanDisclosure(complete: PlanProgress.isComplete(items), interacting: false)
                state.setPlanSurface(.activity, mounted: true)
            }
            .onHover { inside in
                interacting = inside
                state.updatePlanDisclosure(complete: PlanProgress.isComplete(items), interacting: inside)
            }
            .onChange(of: PlanProgress.isComplete(items)) { _, complete in
                state.updatePlanDisclosure(complete: complete, interacting: interacting)
            }
            .onDisappear { state.setPlanSurface(.activity, mounted: false) }
            .onChange(of: state.planRevealToken) { _, _ in
                PlanRevealHighlight.flash($highlighted, reduceMotion: reduceMotion)
            }
        }
    }

    // MARK: - Header

    private func header(_ items: [PlanItem]) -> some View {
        let complete = PlanProgress.isComplete(items)
        return Button {
            withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) { state.isPlanExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(state.isPlanExpanded ? 90 : 0))
                    .frame(width: 10)

                if complete {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(complete ? "Plan complete" : "Plan")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 6)

                if !complete {
                    PlanProgressBar(fraction: PlanProgress.fraction(items) ?? 0, tint: .pcodeRunning)
                        .frame(width: 76, height: 3)
                        .accessibilityHidden(true)
                }
                Text(PlanProgress.countLabel(items))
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
        .help(state.isPlanExpanded ? "" : (PlanProgress.headline(items) ?? ""))
        .accessibilityLabel(TaskStripSummary.accessibilityLabel(items))
        .accessibilityValue(state.isPlanExpanded ? "expanded" : "collapsed")
        .accessibilityHint(state.isPlanExpanded ? "Hides the steps" : "Shows the steps")
    }
}
