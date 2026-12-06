import SwiftUI

/// Color helper shared by the titlebar usage pill and the native usage popover.
enum PCodeUsageStyle {
    /// Warning level for a window: by pace against its reset when that is known (80% used
    /// with a day left is fine, 50% on day one is not), else by how full it is.
    static func pace(for window: PCodeUsageWindow, now: Date) -> PCodeUsagePace {
        if let pace = window.pace(now: now) { return pace }
        // Past its reset, the percent is the old window's; the new one starts empty.
        if window.hasReset(now: now) { return .onTrack }
        if window.usedPercent >= 90 { return .wellOver }
        if window.usedPercent >= 75 { return .over }
        return .onTrack
    }

    static func accentColor(for window: PCodeUsageWindow, now: Date) -> Color {
        switch pace(for: window, now: now) {
        case .wellOver: return .red.opacity(0.9)
        case .over: return .orange.opacity(0.9)
        case .onTrack: return .secondary
        }
    }

    static func barFillColor(for window: PCodeUsageWindow, now: Date) -> Color {
        switch pace(for: window, now: now) {
        case .wellOver: return .red.opacity(0.85)
        case .over: return .orange.opacity(0.85)
        case .onTrack: return .accentColor.opacity(0.82)
        }
    }

    static func relativeUpdatedText(from date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 { return "Updated just now" }
        let minutes = elapsed / 60
        if minutes < 60 { return "Updated \(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "Updated \(hours)h ago" }
        return "Updated \(hours / 24)d ago"
    }
}

/// One provider's slice in the multi-provider titlebar usage pill.
struct PCodeTitleBarUsageEntry: Identifiable, Equatable {
    let provider: String
    let shortName: String
    let windows: [PCodeUsageWindow]
    let isActive: Bool
    let isStale: Bool

    var id: String { provider }
}

/// Clickable titlebar pill showing the active provider (with window labels) plus any
/// other recently-used providers in compact percentage form. Adapts gracefully when
/// the window narrows via `ViewThatFits`, and toggles the Plan Usage card below it.
struct PCodeTitleBarUsageButton: View {
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let clock: Date
    @Binding var isPopoverPresented: Bool

    @State private var isHovered = false

    private var activeProvider: String? {
        PCodeUsageStore.provider(forModel: activeModel)
    }

    private var entries: [PCodeTitleBarUsageEntry] {
        usageStore.recentProviders(activeModel: activeModel, now: clock).compactMap { provider in
            let windows = usageStore.titleBarWindows(forProvider: provider, activeModel: activeModel)
            guard !windows.isEmpty else { return nil }
            return PCodeTitleBarUsageEntry(
                provider: provider,
                shortName: PCodeUsageStore.shortName(for: provider),
                windows: windows,
                isActive: provider == activeProvider,
                isStale: usageStore.isStale(provider: provider, now: clock))
        }
    }

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            Group {
                if entries.isEmpty {
                    compactIconLabel
                } else {
                    ViewThatFits(in: .horizontal) {
                        multiProviderLabel(entries)
                        if let first = entries.first, entries.count > 1 {
                            singleProviderLabel(first, hiddenCount: entries.count - 1)
                        }
                        compactIconLabel
                    }
                }
            }
            .padding(.horizontal, entries.isEmpty ? 7 : 8)
            .padding(.vertical, 2.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isHovered || isPopoverPresented ? 0.11 : 0.06))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Plan usage (⌘⇧U / /usage)")
        .accessibilityLabel("Plan usage")
    }

    private var compactIconLabel: some View {
        Image(systemName: "gauge.medium")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(height: 14)
    }

    private func multiProviderLabel(_ items: [PCodeTitleBarUsageEntry]) -> some View {
        HStack(spacing: 7) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.14))
                        .frame(width: 1, height: 9)
                }
                entryView(entry, verbose: entry.isActive || items.count == 1)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func singleProviderLabel(_ entry: PCodeTitleBarUsageEntry, hiddenCount: Int) -> some View {
        HStack(spacing: 5) {
            entryView(entry, verbose: true)
            if hiddenCount > 0 {
                Text("+\(hiddenCount)")
                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.65))
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func entryView(_ entry: PCodeTitleBarUsageEntry, verbose: Bool) -> some View {
        HStack(spacing: 4) {
            Text(entry.shortName)
                .font(.system(size: 10.5, weight: entry.isActive ? .semibold : .medium))
                .foregroundStyle(entry.isActive ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.75))

            HStack(spacing: verbose ? 4.5 : 3) {
                ForEach(Array(entry.windows.enumerated()), id: \.offset) { index, window in
                    if index > 0 {
                        Text("·")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.secondary.opacity(0.45))
                    }
                    HStack(spacing: 2.5) {
                        // Compact entries drop the static names but keep the weekly
                        // countdown, which a percent alone cannot be read without.
                        if let label = window.titleBarLabel(verbose: verbose, now: clock) {
                            Text(label)
                                .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                                .foregroundStyle(.secondary.opacity(0.75))
                        }
                        Text(window.titleBarValue(verbose: verbose))
                            .font(.system(size: 11, weight: entry.isActive ? .medium : .regular).monospacedDigit())
                            .foregroundStyle(PCodeUsageStyle.accentColor(for: window, now: clock))
                    }
                }
            }
        }
        .opacity(entry.isStale ? 0.65 : 1.0)
    }
}

/// Plan usage as an in-window card anchored under the titlebar pill: an overlay rather
/// than an `NSPopover`, so it follows the terminal's theme and works cleanly under
/// `.fullSizeContentView` without a popover window's quirks.
struct PCodeUsageCard: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let directory: String
    var maxBodyHeight: CGFloat? = nil
    let dismiss: () -> Void

    var body: some View {
        PCodeUsagePopoverView(
            usageStore: usageStore,
            activeModel: activeModel,
            directory: directory,
            maxBodyHeight: maxBodyHeight,
            dismiss: dismiss)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(ghostty.config.backgroundColor)
                    .shadow(color: .black.opacity(0.35), radius: 14, x: 0, y: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ghostty.config.splitDividerColor, lineWidth: 1))
            .environment(\.colorScheme, NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark)
    }
}

/// Native view displaying plan usage across all subscription providers.
struct PCodeUsagePopoverView: View {
    @ObservedObject var usageStore: PCodeUsageStore
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let activeModel: String
    let directory: String
    var maxBodyHeight: CGFloat? = nil
    let dismiss: () -> Void

    @State private var clock = Date()
    private static let clockTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var activeProvider: String? {
        PCodeUsageStore.provider(forModel: activeModel)
    }

    private var profileRefreshKey: String {
        "\(profileStore.profile(forProject: directory).id.uuidString):\(directory)"
    }

    /// Canonical order with hidden providers moved to the bottom (no other reordering).
    private var providers: [String] {
        usageStore.popoverProviders
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()

            let list = VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                    if index > 0 {
                        Divider()
                    }
                    providerSection(provider)
                }
            }
            .padding(14)

            if let maxBodyHeight {
                ScrollView(.vertical) {
                    list
                }
                .frame(maxHeight: maxBodyHeight)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                list
            }

            if let total = usageStore.totalUsage, let amount = total.formattedAmount {
                Divider()
                totalFooter(total, amount: amount)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            } else if usageStore.totalUsage == nil, usageStore.isLoadingTotal {
                Divider()
                HStack(spacing: 8) {
                    Text("All-time API value")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .frame(width: 320)
        .onAppear {
            clock = Date()
            usageStore.refreshAll(directory: directory, force: false)
        }
        .onChange(of: profileRefreshKey) {
            clock = Date()
            usageStore.refreshAll(directory: directory, force: false)
        }
        .onReceive(Self.clockTimer) { _ in
            clock = Date()
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Plan Usage")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)

            let profile = profileStore.profile(forProject: directory)
            if !profile.isDefault {
                Text(profile.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
            }

            Spacer(minLength: 8)

            if usageStore.isRefreshingAny {
                Text("Updating…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else if let updated = PCodeUsageStyle.relativeUpdatedText(from: usageStore.latestUpdate, now: clock) {
                Text(updated)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Button {
                clock = Date()
                usageStore.refreshAll(directory: directory, force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(usageStore.isRefreshingAny)
            .opacity(usageStore.isRefreshingAny ? 0.5 : 1)
            .help("Refresh all providers")
            .accessibilityLabel("Refresh all providers")

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
            .accessibilityLabel("Close")
        }
    }

    private func providerSection(_ provider: String) -> some View {
        let isActive = provider == activeProvider
        let isHidden = usageStore.isHidden(provider)
        let isLoading = usageStore.loadingProviders.contains(provider)
        let usage = usageStore.usageByProvider[provider]
        let error = usageStore.errorByProvider[provider]

        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(PCodeUsageStore.displayName(for: provider))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isHidden ? .secondary : .primary)

                    if isActive {
                        Text("Active")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.accentColor.opacity(0.14))
                            )
                    }

                    Spacer(minLength: 8)

                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                    }

                    Button {
                        usageStore.toggleHidden(provider)
                    } label: {
                        Image(systemName: isHidden ? "eye.slash" : "eye")
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(isHidden ? Color.secondary.opacity(0.55) : Color.secondary.opacity(0.85))
                            .frame(width: 20, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isHidden ? "Show in titlebar" : "Hide from titlebar")
                    .accessibilityLabel(isHidden ? "Show \(PCodeUsageStore.displayName(for: provider)) in titlebar" : "Hide \(PCodeUsageStore.displayName(for: provider)) from titlebar")
                }

                if let email = usageStore.email(forProvider: provider) {
                    Text(email)
                        .font(.system(size: 10.5))
                        .foregroundStyle(isHidden ? Color.secondary.opacity(0.75) : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(email)
                }
            }

            if let usage {
                if provider == "antigravity", let groups = usage.groups, !groups.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(group.name)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                ForEach(group.windows) { window in
                                    windowRow(window)
                                }
                            }
                        }
                    }
                } else if !usage.windows.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(usage.windows) { window in
                            windowRow(window)
                        }
                    }
                } else {
                    Text("No limits reported for this login.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if let error, !error.isEmpty {
                    Text("Refresh failed: \(error)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .lineLimit(2)
                }
            } else if isLoading {
                Text("Checking usage…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if let error, !error.isEmpty {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("No usage data yet.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func windowRow(_ window: PCodeUsageWindow) -> some View {
        let ratio = window.fillRatio
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.popoverLabel)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.primary.opacity(0.9))

                Spacer(minLength: 4)

                if let reset = window.resetDescription(now: clock) {
                    Text(reset)
                        .font(.system(size: 10, weight: .regular).monospacedDigit())
                        .foregroundStyle(.secondary.opacity(0.85))
                }

                Text("\(window.usedPercent)%")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(PCodeUsageStyle.accentColor(for: window, now: clock))
                    .frame(minWidth: 30, alignment: .trailing)
            }

            GeometryReader { geo in
                let width = geo.size.width
                let fillWidth = ratio > 0 ? max(3, width * ratio) : 0
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.10))
                    if fillWidth > 0 {
                        Capsule(style: .continuous)
                            .fill(PCodeUsageStyle.barFillColor(for: window, now: clock))
                            .frame(width: fillWidth)
                    }
                    // Where even spending would be by now: fill short of the tick is
                    // headroom, fill past it is burning faster than the window allows.
                    if let expected = window.evenPacePercent(now: clock) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.7))
                            .frame(width: 1.5, height: 10)
                            .offset(x: min(width - 1.5, max(0, width * expected / 100 - 0.75)))
                    }
                }
                .frame(height: geo.size.height)
            }
            .frame(height: 4)

            if let subtitle = window.spendDescription ?? window.apiEquivalentDescription(now: clock) {
                Text(subtitle)
                    .font(.system(size: 10, weight: .regular).monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.85))
                    .padding(.top, 2)
            }
        }
        // On the whole row: the 4pt bar alone is too thin a hover target.
        .contentShape(Rectangle())
        .help(window.rowTooltip(now: clock))
        .accessibilityElement(children: .combine)
        .accessibilityHint(window.rowTooltip(now: clock))
    }

    private func totalFooter(_ total: PCodeUsageTotal, amount: String) -> some View {
        let tip = total.tooltip()
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("All-time API value")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.9))

                Spacer(minLength: 8)

                Text(amount)
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            if let subtitle = total.subtitle() {
                Text(subtitle)
                    .font(.system(size: 10, weight: .regular).monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .contentShape(Rectangle())
        .help(tip)
        .accessibilityElement(children: .combine)
        .accessibilityHint(tip)
    }
}
