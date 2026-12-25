import SwiftUI

/// The model's plan, in the places that share this file's logic:
/// - the native composer's status strip shows a compact progress meter (`Plan 2/7` over a
///   thin bar, like the toolbar's context meter), there whether or not the Session
///   Inspector is open;
/// - clicking it shows the checklist in a drawer at the top of the transcript
///   (`PlanDrawer.swift`);
/// - the Session Inspector's Activity tab shows the checklist pinned above the agents
///   and commands (`InspectorPlanSection`);
/// - the Files tab's start page lists the steps until the session's first edit
///   (`SessionStartView`).
/// Fed by the host's `plan_changed` (`HostClientState.plan`); all hide with no plan.
///
/// Counts, weights and glyphs follow the terminal's task list: `panel_title` (completed
/// over every step), `plan_sizes.plan_progress`, and `tool_panel.PLAN_ICONS`.
enum PlanProgress {
    /// `plan_sizes.SIZE_WEIGHTS`; an unsized step counts as M.
    static let weights: [String: Double] = ["S": 1, "M": 3, "L": 8]

    /// `plan_progress`: 0...1 weighted by size, cancelled steps left out, the running
    /// step counted half. Nil when nothing counts.
    static func fraction(_ items: [PlanItem]) -> Double? {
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
    static func count(_ items: [PlanItem]) -> (completed: Int, total: Int) {
        (items.filter { $0.status == "completed" }.count, items.count)
    }

    /// The step in flight, as the terminal names it: its active form, else its content.
    static func current(_ items: [PlanItem]) -> String? {
        guard let step = items.first(where: { $0.status == "in_progress" }) else { return nil }
        let text = step.activeForm.isEmpty ? step.content : step.activeForm
        return text.isEmpty ? nil : text
    }

    /// The step in flight and the count, for the line that follows a running turn. Nil between
    /// steps, when the strip's meter already has the count.
    static func liveLabel(_ items: [PlanItem]) -> String? {
        current(items).map { "· \($0) · \(countLabel(items))" }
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
    static func isVisible(_ items: [PlanItem]) -> Bool {
        !items.isEmpty
    }

    /// `3/6`, as the strip and the section's header both show it.
    static func countLabel(_ items: [PlanItem]) -> String {
        let count = count(items)
        return "\(count.completed)/\(count.total)"
    }

    /// Every step that counts is completed (cancelled ones don't count).
    static func isComplete(_ items: [PlanItem]) -> Bool {
        let counted = items.filter { $0.status != "cancelled" }
        return !counted.isEmpty && counted.allSatisfy { $0.status == "completed" }
    }

    /// One-line summary of the plan's state for tooltips and accessibility: the step in
    /// flight, or that the plan is done. Nil between steps, when only the count has news.
    static func headline(_ items: [PlanItem]) -> String? {
        if let current = current(items) { return current }
        return isComplete(items) ? "Plan complete" : nil
    }

    /// The step a long list should keep in view: the one in flight, else the next one
    /// still to do (blocked or not started), else none (the plan is done).
    static func focusStepID(_ items: [PlanItem]) -> String? {
        let ordered = rows(items).map(\.item)
        if let running = ordered.first(where: { $0.status == "in_progress" }) { return running.id }
        return ordered.first { !Status($0.status).isSettled }?.id
    }

    /// A step's text: its active form while it runs, else what it is to do.
    static func title(_ item: PlanItem) -> String {
        item.status == "in_progress" && !item.activeForm.isEmpty ? item.activeForm : item.content
    }

    static let sectionRowHeight: CGFloat = 24
    /// How tall a step list may get beside content `height` tall: about a third of it
    /// (never under five rows' worth, never over eleven), so a long plan scrolls inside
    /// instead of pushing the activity list away or covering the transcript.
    static func listCap(besideHeight height: CGFloat) -> CGFloat {
        min(11 * sectionRowHeight, max(5 * sectionRowHeight, (height * 0.36).rounded()))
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
    static func rows(_ items: [PlanItem]) -> [(item: PlanItem, depth: Int)] {
        let ids = Set(items.map(\.id))
        var children: [String: [PlanItem]] = [:]
        var roots: [PlanItem] = []
        for item in items {
            if let parent = item.parentID, parent != item.id, ids.contains(parent) {
                children[parent, default: []].append(item)
            } else {
                roots.append(item)
            }
        }
        var result: [(PlanItem, Int)] = []
        var seen: Set<String> = []
        func visit(_ item: PlanItem, _ depth: Int) {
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

/// The strip's plan meter: `Plan 2/7` with the progress bar hanging under it, the twin of
/// the toolbar's context meter below. Its width only changes with the count's digits; the
/// step in flight is in the tooltip and the checklist, which a click shows or hides.
struct TaskStripSummary: View {
    private static let barHeight: CGFloat = 2.5

    let items: [PlanItem]
    /// The checklist is showing (in the drawer or the inspector), so the meter stays lit.
    var isOpen = false
    /// Nil where the meter is only a picture (a snapshot pane).
    var onToggle: (() -> Void)?

    @State private var hovered = false
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        let complete = PlanProgress.isComplete(items)
        let done = Color.pcodeSuccess.opacity(0.9)
        let meter = HStack(spacing: 4) {
            if complete {
                Image(systemName: "checkmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(done)
                    .accessibilityHidden(true)
            }
            Text((density.hasOverflow ? "" : "Plan ") + PlanProgress.countLabel(items))
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(isOpen || hovered ? .primary : .secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        // An overlay, as in the context meter, so the text stays on the strip's
        // centre line with the pills beside it.
        .overlay(alignment: .bottom) {
            PlanProgressBar(
                fraction: PlanProgress.fraction(items) ?? 0,
                tint: complete ? done : .accentColor)
                .frame(height: Self.barHeight)
                .offset(y: Self.barHeight + 2)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 4)
        // The whole height of the strip takes the click, not just the glyphs.
        .frame(height: ComposerStatus.stripHeight)
        .contentShape(Rectangle())

        if let onToggle {
            Button(action: onToggle) { meter }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help(Self.tooltip(items, isOpen: isOpen))
                .accessibilityLabel(Self.accessibilityLabel(items))
                .accessibilityValue(isOpen ? "expanded" : "collapsed")
                .accessibilityHint(isOpen ? "Hides the steps" : "Shows the steps")
        } else {
            meter
                .help(Self.tooltip(items, isOpen: isOpen))
                .accessibilityLabel(Self.accessibilityLabel(items))
        }
    }

    static func tooltip(_ items: [PlanItem], isOpen: Bool = false) -> String {
        let action = ShortcutAction.togglePlan.help("\(isOpen ? "Hide" : "Show") plan")
        let count = PlanProgress.countLabel(items)
        if let headline = PlanProgress.headline(items) {
            return "\(count) · \(headline) · \(action)"
        }
        return "Plan \(count) · \(action)"
    }

    static func accessibilityLabel(_ items: [PlanItem]) -> String {
        let count = PlanProgress.count(items)
        let base = "Plan, \(count.completed) of \(count.total) steps completed"
        return PlanProgress.headline(items).map { "\(base), \($0)" } ?? base
    }
}

struct PlanProgressBar: View {
    let fraction: Double
    var tint: Color = .accentColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: Motion.scaled(0.32))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(tint)
                    .frame(width: max(0, min(1, fraction)) * geometry.size.width)
                    .animation(Self.animation(reduceMotion: reduceMotion), value: fraction)
            }
        }
    }
}

extension ComposerSession {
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
