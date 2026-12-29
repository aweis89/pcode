import SwiftUI

/// What each subscription on the Mac has used of its limits: the Mac's Plan Usage panel.
struct UsageSheet: View {
    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var isLoading = false
    /// Counts the times to read it again; each cancels the one before.
    @State private var reads = 0

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 30)) { timeline in
                List {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(gateway.plans) { PlanSection(plan: $0, now: timeline.date) }
                }
            }
            .overlay {
                if gateway.plans.isEmpty, problem == nil {
                    if isLoading {
                        ProgressView("Reading usage")
                    } else {
                        ContentUnavailableView(
                            "No plan usage", systemImage: "gauge.medium",
                            description: Text("Claude, Codex, Antigravity and Grok subscriptions signed in on your Mac show here."))
                    }
                }
            }
            .navigationTitle("Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if isLoading {
                        ProgressView().accessibilityLabel("Reading usage")
                    } else {
                        Button("Refresh", systemImage: "arrow.clockwise") { reads += 1 }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: reads) { await load() }
    }

    /// What the Mac last read shows at once, and then what the providers say now.
    private func load() async {
        isLoading = true
        problem = nil
        var failure = gateway.plans.isEmpty ? await gateway.loadUsage(refresh: false) : nil
        if failure == nil, !Task.isCancelled { failure = await gateway.loadUsage(refresh: true) }
        guard !Task.isCancelled else { return }
        problem = failure
        isLoading = false
    }
}

private struct PlanSection: View {
    let plan: UsagePlan
    let now: Date

    var body: some View {
        Section {
            if plan.groups.isEmpty {
                ForEach(plan.windows) { WindowRow(window: $0, now: now) }
            } else {
                ForEach(plan.groups) { group in
                    ForEach(group.windows) { WindowRow(window: $0, family: group.name, now: now) }
                }
            }
        } header: {
            Text(plan.name).font(.subheadline.weight(.semibold)).textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                if !plan.error.isEmpty { Text("Could not read it: \(plan.error)") }
                if let updated = UsageStyle.relativeUpdatedText(from: plan.readAt, now: now) { Text(updated) }
            }
        }
    }
}

private struct WindowRow: View {
    let window: UsageWindow
    var family: String?
    let now: Date
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Past its reset, the reading is about the limit before.
        let hasReset = window.hasReset(now: now)
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.popoverLabel)
                Spacer(minLength: 8)
                Text(hasReset ? "Reset" : window.titleBarValue(verbose: true))
                    .fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(UsageStyle.warningInk(for: window, now: now, scheme: scheme) ?? .primary)
            }
            if !hasReset {
                UsageTrack(
                    window: window, now: now, accentColor: .accentColor, isActivePlan: true, trackHeight: 7,
                    haloColor: Color(.secondarySystemGroupedBackground))
            }
            if !details(hasReset: hasReset).isEmpty {
                Text(details(hasReset: hasReset)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func details(hasReset: Bool) -> String {
        let reset = hasReset ? nil : window.resetDescription(now: now).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let forecast = hasReset ? nil : window.forecastDescription(now: now)
        return [family, reset, forecast].compactMap { $0 }.joined(separator: " · ")
    }
}
