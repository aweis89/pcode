import SwiftUI

/// The model's plan, in two places that share this file's logic:
/// - the native composer's status strip shows a compact progress pill (mini bar + `2/7`,
///   or a green checkmark + `7/7` when complete), there whether or not the Session
///   Inspector is open;
/// - the Session Inspector's Activity tab shows the whole checklist, pinned above the
///   agents and commands (`PCodeInspectorPlanSection`). Clicking the strip opens it.
/// Fed by the host's `plan_changed` (`PCodeHostClientState.plan`); both hide with no plan.
///
/// Counts, weights and glyphs follow the terminal's task list: `panel_title` (completed
/// over every step), `plan_sizes.plan_progress`, and `tool_panel.PLAN_ICONS`.
enum PCodePlanProgress {
    /// `plan_sizes.SIZE_WEIGHTS`; an unsized step counts as M.
    static let weights: [String: Double] = ["S": 1, "M": 3, "L": 8]

    /// `plan_progress`: 0...1 weighted by size, cancelled steps left out, the running
    /// step counted half. Nil when nothing counts.
    static func fraction(_ items: [PCodePlanItem]) -> Double? {
        var total = 0.0
        var done = 0.0
        for item in items where item.status != "cancelled" {
            let weight = weights[item.size ?? "M"] ?? weights["M"]!
            total += weight
            if item.status == "completed" {
                done += weight
            } else if item.status == "in_progress" {
                done += weight / 2
            }
        }
        return total > 0 ? done / total : nil
    }

    /// `Tasks 2/7`: completed steps over all of them.
    static func count(_ items: [PCodePlanItem]) -> (completed: Int, total: Int) {
        (items.filter { $0.status == "completed" }.count, items.count)
    }

    /// The step in flight, as the terminal names it: its active form, else its content.
    static func current(_ items: [PCodePlanItem]) -> String? {
        guard let step = items.first(where: { $0.status == "in_progress" }) else { return nil }
        let text = step.activeForm.isEmpty ? step.content : step.activeForm
        return text.isEmpty ? nil : text
    }

    /// The steps a plan step can be in; an unknown status reads as not started.
    enum Status: String, Equatable, Sendable {
        case pending
        case inProgress = "in_progress"
        case completed
        case cancelled
        case blocked

        init(_ raw: String) {
            self = Status(rawValue: raw) ?? .pending
        }

        /// Spoken and tooltip form.
        var label: String {
            switch self {
            case .pending: return "Not started"
            case .inProgress: return "In progress"
            case .completed: return "Completed"
            case .cancelled: return "Cancelled"
            case .blocked: return "Blocked"
            }
        }

        /// Done with, one way or the other: drawn quietly.
        var isSettled: Bool { self == .completed || self == .cancelled }
    }

    /// The Plan section is there only for a session that has a plan.
    static func isVisible(_ items: [PCodePlanItem]) -> Bool {
        !items.isEmpty
    }

    /// `3/6`, as the strip and the section's header both show it.
    static func countLabel(_ items: [PCodePlanItem]) -> String {
        let count = count(items)
        return "\(count.completed)/\(count.total)"
    }

    /// Every step that counts is completed (cancelled ones don't count).
    static func isComplete(_ items: [PCodePlanItem]) -> Bool {
        let counted = items.filter { $0.status != "cancelled" }
        return !counted.isEmpty && counted.allSatisfy { $0.status == "completed" }
    }

    /// One-line summary of the plan's state for tooltips and accessibility: the step in
    /// flight, or that the plan is done. Nil between steps, when only the count has news.
    static func headline(_ items: [PCodePlanItem]) -> String? {
        if let current = current(items) { return current }
        return isComplete(items) ? "Plan complete" : nil
    }

    /// The step a long list should keep in view: the one in flight, else the next one
    /// still to do (blocked or not started), else none (the plan is done).
    static func focusStepID(_ items: [PCodePlanItem]) -> String? {
        let ordered = rows(items).map(\.item)
        if let running = ordered.first(where: { $0.status == "in_progress" }) { return running.id }
        return ordered.first { !Status($0.status).isSettled }?.id
    }

    /// A step's text: its active form while it runs, else what it is to do.
    static func title(_ item: PCodePlanItem) -> String {
        item.status == "in_progress" && !item.activeForm.isEmpty ? item.activeForm : item.content
    }

    static let sectionRowHeight: CGFloat = 24
    /// How tall the section's step list may get in a tab `tabHeight` tall: its rows when
    /// they fit, else about a third of the tab (never under five rows' worth, never over
    /// eleven), so a long plan scrolls inside instead of pushing the activity list away.
    static func listHeight(rowCount: Int, tabHeight: CGFloat) -> CGFloat {
        let natural = CGFloat(max(0, rowCount)) * sectionRowHeight
        let cap = min(11 * sectionRowHeight, max(5 * sectionRowHeight, (tabHeight * 0.36).rounded()))
        return min(natural, cap)
    }

    /// `tool_panel.PLAN_ICONS`, with `ACTIVE_TASK_ICON` for the running step.
    static func glyph(_ status: String) -> String {
        switch status {
        case "completed": return "✔"
        case "cancelled": return "–"
        case "in_progress": return "↺"
        case "blocked": return "!"
        default: return "○"
        }
    }

    /// The steps in reading order with their depth: each step's children (by `parent_id`)
    /// right after it. A step whose parent is not in the plan stays at the top level.
    static func rows(_ items: [PCodePlanItem]) -> [(item: PCodePlanItem, depth: Int)] {
        let ids = Set(items.map(\.id))
        var children: [String: [PCodePlanItem]] = [:]
        var roots: [PCodePlanItem] = []
        for item in items {
            if let parent = item.parentID, parent != item.id, ids.contains(parent) {
                children[parent, default: []].append(item)
            } else {
                roots.append(item)
            }
        }
        var result: [(PCodePlanItem, Int)] = []
        var seen: Set<String> = []
        func visit(_ item: PCodePlanItem, _ depth: Int) {
            // A cycle in `parent_id` would otherwise recurse forever.
            guard seen.insert(item.id).inserted || item.id.isEmpty else { return }
            result.append((item, depth))
            for child in children[item.id] ?? [] { visit(child, depth + 1) }
        }
        roots.forEach { visit($0, 0) }
        // Anything only reachable through a cycle still gets listed.
        for item in items where !item.id.isEmpty && !seen.contains(item.id) { visit(item, 0) }
        return result
    }
}

/// The strip's compact plan pill: progress bar (or checkmark when complete) and count,
/// with the active step in the hover tooltip. Clicking opens the plan in the Session Inspector.
struct PCodeTaskStripSummary: View {
    /// Generous: the strip's other items outrank the pill, so it only reaches this when the
    /// row has room to spare, and shrinks (truncating the step) when it doesn't.
    static let activeTextMaxWidth: CGFloat = 440

    let items: [PCodePlanItem]
    /// Nil in a pane that isn't interactive (a peek): the pill is then just a label.
    var onOpen: (() -> Void)?

    @State private var hovered = false

    var body: some View {
        let complete = PCodePlanProgress.isComplete(items)
        Button { onOpen?() } label: {
            HStack(spacing: 5) {
                if complete {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.green.opacity(0.9))
                        .accessibilityHidden(true)
                } else {
                    PCodePlanProgressBar(fraction: PCodePlanProgress.fraction(items) ?? 0)
                        .frame(width: 28, height: 3)
                        .accessibilityHidden(true)
                }
                Text(PCodePlanProgress.countLabel(items))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !complete, let activeText = PCodePlanProgress.current(items) {
                    PCodeCappedWidthLayout(maxWidth: Self.activeTextMaxWidth) {
                        Text("· \(activeText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(hovered ? 0.10 : 0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 && onOpen != nil }
        .help(Self.tooltip(items))
        .accessibilityLabel(Self.accessibilityLabel(items))
        .accessibilityHint("Opens the plan in the Session Inspector")
    }

    static func tooltip(_ items: [PCodePlanItem]) -> String {
        let count = PCodePlanProgress.countLabel(items)
        if let headline = PCodePlanProgress.headline(items) {
            return "\(count) · \(headline) · Show plan (⇧⌘K)"
        }
        return "Plan \(count) · Show plan (⇧⌘K)"
    }

    static func accessibilityLabel(_ items: [PCodePlanItem]) -> String {
        let count = PCodePlanProgress.count(items)
        let base = "Plan, \(count.completed) of \(count.total) steps completed"
        return PCodePlanProgress.headline(items).map { "\(base), \($0)" } ?? base
    }
}

/// Caps a single child's width at `maxWidth` without stretching shorter content to fill it.
/// Plain `.frame(maxWidth:)` expands up to `maxWidth` when given extra room in a priority
/// `HStack`, which leaves empty trailing padding inside a right-anchored pill.
private struct PCodeCappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cap = max(0, maxWidth)
        let clampedWidth = proposal.width.map { min($0, cap) } ?? cap
        return child.sizeThatFits(ProposedViewSize(width: clampedWidth, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let width = min(bounds.width, max(0, maxWidth))
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: width, height: bounds.height)
        )
    }
}

struct PCodePlanProgressBar: View {
    let fraction: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(Color.accentColor)
                    .frame(width: max(0, min(1, fraction)) * geometry.size.width)
            }
        }
        .animation(PCodeMotion.disclosure(reduceMotion: reduceMotion), value: fraction)
    }
}

extension PCodeComposerSession {
    /// Test hook, off unless `PCODE_DEBUG_PLAN_FILE` is set: while attached, that file's
    /// JSON plan items are fed in as the host's `plan_changed` whenever the file changes,
    /// so the strip and the inspector's Plan section can be driven without a model that
    /// plans (the preview runtime doesn't).
    func startDebugPlanFeed() {
        guard debugPlanTimer == nil,
              let path = ProcessInfo.processInfo.environment["PCODE_DEBUG_PLAN_FILE"], !path.isEmpty
        else { return }
        var last: Data?
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data != last,
                  let items = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return }
            last = data
            self.receive("plan_changed", [items], [:])
        }
        RunLoop.main.add(timer, forMode: .common)
        debugPlanTimer = timer
    }
}
