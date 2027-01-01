import SwiftUI

/// What each subscription on the Mac has used of its limits: the Mac's Plan Usage panel.
struct UsageSheet: View {
    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var isLoading = false
    /// Counts the times to read it again; each cancels the one before.
    @State private var reads = 0

    private struct LoadKey: Equatable {
        let selection: Int
        let reads: Int
    }

    private var activeProfile: UsageProfile? {
        if let id = gateway.selectedUsageProfile,
           let match = gateway.usageProfiles.first(where: { $0.id == id }) {
            return match
        }
        return gateway.usageProfiles.first
    }

    private var profileBinding: Binding<String> {
        Binding(
            get: { activeProfile?.id ?? "" },
            set: { gateway.selectUsageProfile($0) })
    }

    private var emptyDescription: String {
        if gateway.usageProfiles.count > 1, let active = activeProfile {
            return "Claude, ChatGPT, Antigravity and Grok subscriptions signed in for \(active.name) on your Mac show here."
        }
        return "Claude, ChatGPT, Antigravity and Grok subscriptions signed in on your Mac show here."
    }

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
                            description: Text(emptyDescription))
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
                if gateway.usageProfiles.count > 1, let active = activeProfile {
                    ToolbarItem(placement: .principal) {
                        Menu {
                            Picker("Profile", selection: profileBinding) {
                                ForEach(gateway.usageProfiles) { profile in
                                    Text(profile.name).tag(profile.id)
                                }
                            }
                        } label: {
                            VStack(spacing: 1) {
                                Text("Usage")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                HStack(spacing: 3) {
                                    Text(active.name)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("Usage profile, \(active.name)")
                        .accessibilityHint("Switches which profile's plan usage is shown")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: LoadKey(selection: gateway.usageSelectionVersion, reads: reads)) { await load() }
    }

    /// What the Mac last read shows at once, and then what the providers say now.
    private func load() async {
        isLoading = true
        problem = nil
        let version = gateway.usageSelectionVersion
        let initial = gateway.selectedUsageProfile
        var failure = gateway.hasLoadedUsage(for: initial)
            ? nil
            : await gateway.loadUsage(profile: initial, refresh: false)
        // A deleted-profile fallback bumps `usageSelectionVersion`; let the new `.task` take over.
        guard !Task.isCancelled, gateway.usageSelectionVersion == version else { return }
        if failure == nil {
            let current = gateway.selectedUsageProfile
            failure = await gateway.loadUsage(profile: current, refresh: true)
            guard !Task.isCancelled, gateway.usageSelectionVersion == version else { return }
        }
        problem = failure
        isLoading = false
    }
}

private struct PlanSection: View {
    let plan: UsagePlan
    let now: Date

    private var hasGroupWindows: Bool {
        plan.groups.contains(where: { !$0.windows.isEmpty })
    }

    private var hasMeters: Bool {
        !plan.windows.isEmpty || hasGroupWindows
    }

    var body: some View {
        Section {
            if hasMeters {
                if hasGroupWindows {
                    ForEach(plan.groups) { group in
                        ForEach(group.windows) { WindowRow(window: $0, family: group.name, now: now) }
                    }
                } else {
                    ForEach(plan.windows) { WindowRow(window: $0, now: now) }
                }
            } else if let url = plan.manageURL {
                Link(destination: url) {
                    HStack {
                        Text("Manage usage")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            Text(plan.name).font(.subheadline.weight(.semibold)).textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                if !hasMeters, plan.manageURL != nil, let hint = plan.displayManageHint {
                    Text(hint)
                }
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
