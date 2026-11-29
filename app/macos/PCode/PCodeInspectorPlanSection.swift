import SwiftUI

/// The session's plan, pinned at the top of the Activity tab: a one-line header (progress
/// bar, `3/6`, the step in flight) over the full checklist. It is the only place the whole
/// list is shown; the composer's strip keeps just the one line and opens this.
///
/// The list is capped (`PCodePlanProgress.listHeight`) and scrolls inside, with the step
/// in flight kept in view, so a long plan never pushes the agents and commands away.
struct PCodeInspectorPlanSection: View {
    @ObservedObject var state: PCodeInspectorState
    @ObservedObject var session: PCodeComposerSession
    /// The Activity tab's height, which the list's cap is a share of.
    let tabHeight: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @State private var headerHovered = false

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let items = session.state.plan
        if PCodePlanProgress.isVisible(items) {
            VStack(spacing: 0) {
                header(items)
                PCodePlanProgressBar(fraction: PCodePlanProgress.fraction(items) ?? 0)
                    .frame(height: 2)
                    .padding(.horizontal, 10)
                    .padding(.bottom, state.isPlanExpanded ? 4 : 8)
                    .accessibilityHidden(true)
                if state.isPlanExpanded {
                    list(items)
                        .transition(.opacity)
                }
                Divider().opacity(0.6)
            }
            .background(Color.primary.opacity(isDark ? 0.03 : 0.025))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Plan")
        }
    }

    // MARK: - Header

    private func header(_ items: [PCodePlanItem]) -> some View {
        let headline = PCodePlanProgress.headline(items)
        let complete = PCodePlanProgress.isComplete(items)
        return Button {
            withAnimation(.easeOut(duration: 0.14)) { state.isPlanExpanded.toggle() }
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

                // Collapsed, the header carries the one thing worth knowing: the step in flight.
                if !state.isPlanExpanded, let headline {
                    Text(headline)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .transition(.opacity)
                }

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
        .accessibilityLabel(PCodeTaskStripSummary.accessibilityLabel(items))
        .accessibilityValue(state.isPlanExpanded ? "expanded" : "collapsed")
        .accessibilityHint(state.isPlanExpanded ? "Hides the steps" : "Shows the steps")
    }

    // MARK: - Steps

    private func list(_ items: [PCodePlanItem]) -> some View {
        let rows = PCodePlanProgress.rows(items)
        let height = PCodePlanProgress.listHeight(rowCount: rows.count, tabHeight: tabHeight)
        let focusID = PCodePlanProgress.focusStepID(items)
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        stepRow(row.item, depth: row.depth)
                            .id(Self.rowID(row.item, index: index))
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(height: height)
            .onAppear { reveal(focusID, in: rows, with: proxy, animated: false) }
            .onChange(of: focusID) { reveal($0, in: rows, with: proxy, animated: true) }
            .onChange(of: state.planRevealToken) { _ in reveal(focusID, in: rows, with: proxy, animated: true) }
        }
        .padding(.bottom, 6)
    }

    /// Step ids come from the model; an empty or repeated one still needs its own row id.
    private static func rowID(_ item: PCodePlanItem, index: Int) -> String {
        item.id.isEmpty ? "row-\(index)" : item.id
    }

    private func reveal(
        _ id: String?, in rows: [(item: PCodePlanItem, depth: Int)], with proxy: ScrollViewProxy, animated: Bool
    ) {
        guard let id, !id.isEmpty, rows.contains(where: { $0.item.id == id }) else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private func stepRow(_ item: PCodePlanItem, depth: Int) -> some View {
        let status = PCodePlanProgress.Status(item.status)
        let running = status == .inProgress
        return HStack(spacing: 7) {
            statusIcon(status)
                .frame(width: 14, height: 14)

            Text(PCodePlanProgress.title(item))
                .font(.system(size: 11.5, weight: running ? .medium : .regular))
                .foregroundStyle(status.isSettled ? Color.secondary.opacity(0.75) : Color.primary)
                .strikethrough(status == .cancelled, color: .secondary.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if status == .blocked {
                Text("Blocked")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.orange)
            }
        }
        .padding(.leading, CGFloat(depth) * 14 + 4)
        .padding(.trailing, 6)
        .frame(height: PCodePlanProgress.sectionRowHeight)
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
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(.tertiary)
        case .inProgress:
            ProgressView()
                .controlSize(.mini)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.green.opacity(isDark ? 0.75 : 0.8))
        case .cancelled:
            Image(systemName: "minus.circle")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        case .blocked:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        }
    }
}
