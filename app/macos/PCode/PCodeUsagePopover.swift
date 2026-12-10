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

    /// Higher-contrast numeric value color for the side-rail Usage panel so percentages
    /// stay crisp and scannable in peripheral vision while sessions run.
    static func panelValueColor(for window: PCodeUsageWindow, now: Date) -> Color {
        switch pace(for: window, now: now) {
        case .wellOver: return .red.opacity(0.92)
        case .over: return .orange.opacity(0.92)
        case .onTrack: return .primary.opacity(0.9)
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

/// How `PCodeTitleBarUsageButton` renders in the window title bar.
/// Defaults to `.compact` so the title bar stays calm, while preserving an option to
/// expand the multi-provider meter inline.
enum PCodeTitleBarUsageDisplayMode: String, CaseIterable, Equatable {
    case compact = "compact"
    case inline = "inline"

    static let storageKey = "pcode.titleBarUsageDisplayMode"

    static func resolve(_ rawValue: String?) -> PCodeTitleBarUsageDisplayMode {
        guard let rawValue, let mode = PCodeTitleBarUsageDisplayMode(rawValue: rawValue) else {
            return .compact
        }
        return mode
    }
}

/// Compact single-pill summary derived from the active/recent provider entries.
struct PCodeTitleBarCompactSummary: Equatable {
    let providerShortName: String
    let valueText: String
    let pace: PCodeUsagePace
    let isStale: Bool

    private static func severity(of pace: PCodeUsagePace) -> Int {
        switch pace {
        case .onTrack: return 0
        case .over: return 1
        case .wellOver: return 2
        }
    }

    static func make(entries: [PCodeTitleBarUsageEntry], now: Date) -> PCodeTitleBarCompactSummary? {
        guard let primary = entries.first(where: \.isActive) ?? entries.first,
              let firstWindow = primary.windows.first
        else { return nil }

        // Surface the most urgent window on the active provider (falling back to the first).
        var chosen = firstWindow
        var chosenPace = PCodeUsageStyle.pace(for: firstWindow, now: now)
        for window in primary.windows.dropFirst() {
            let pace = PCodeUsageStyle.pace(for: window, now: now)
            if severity(of: pace) > severity(of: chosenPace) {
                chosen = window
                chosenPace = pace
            }
        }
        return PCodeTitleBarCompactSummary(
            providerShortName: primary.shortName,
            valueText: chosen.titleBarValue(verbose: true),
            pace: chosenPace,
            isStale: primary.isStale
        )
    }

    var accentColor: Color {
        switch pace {
        case .wellOver: return .red.opacity(0.9)
        case .over: return .orange.opacity(0.9)
        case .onTrack: return .secondary
        }
    }
}

/// Clickable titlebar pill showing a single compact usage indicator by default (opening
/// the Plan Usage card on click), with an option to expand the multi-provider meter inline.
struct PCodeTitleBarUsageButton: View {
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let clock: Date
    @Binding var isPopoverPresented: Bool

    @AppStorage(PCodeTitleBarUsageDisplayMode.storageKey)
    private var displayModeRaw = PCodeTitleBarUsageDisplayMode.compact.rawValue
    @State private var isHovered = false

    private var displayMode: PCodeTitleBarUsageDisplayMode {
        PCodeTitleBarUsageDisplayMode.resolve(displayModeRaw)
    }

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

    private var compactSummary: PCodeTitleBarCompactSummary? {
        PCodeTitleBarCompactSummary.make(entries: entries, now: clock)
    }

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            Group {
                if entries.isEmpty {
                    compactIconLabel
                } else if displayMode == .compact, let summary = compactSummary {
                    compactPillLabel(summary)
                } else {
                    ViewThatFits(in: .horizontal) {
                        multiProviderLabel(entries)
                        if let first = entries.first, entries.count > 1 {
                            singleProviderLabel(first, hiddenCount: entries.count - 1)
                        }
                        if let summary = compactSummary {
                            compactPillLabel(summary)
                        }
                        compactIconLabel
                    }
                }
            }
            .padding(.horizontal, entries.isEmpty ? 7 : 8)
            .padding(.vertical, 2.5)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isPopoverPresented
                            ? Color.accentColor.opacity(isHovered ? 0.18 : 0.14)
                            : Color.primary.opacity(isHovered ? 0.10 : 0.045)
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isPopoverPresented ? Color.accentColor.opacity(0.32) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(displayMode == .inline ? "Use Compact Usage Pill" : "Expand Usage Inline in Title Bar") {
                displayModeRaw = (displayMode == .inline
                    ? PCodeTitleBarUsageDisplayMode.compact
                    : PCodeTitleBarUsageDisplayMode.inline).rawValue
            }
        }
        .help("Plan usage (⌘⇧U / /usage)")
        .accessibilityLabel("Plan usage")
    }

    private func compactPillLabel(_ summary: PCodeTitleBarCompactSummary) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "gauge.medium")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(summary.pace == .onTrack ? Color.secondary.opacity(0.8) : summary.accentColor)
            Text(summary.valueText)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(summary.accentColor)
        }
        .frame(height: 14)
        .opacity(summary.isStale ? 0.65 : 1.0)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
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

/// Placement and sizing for the persistent, non-modal right-margin Plan Usage panel.
///
/// When the session transcript has enough clear right-side padding beside its centered
/// reading column, the panel docks quietly inside that margin so it never covers the
/// conversation. When the window is narrower or another right-hand panel is open
/// (Inspector, Conductor, `/btw`, Global Browser, Task Board), it floats cleanly near
/// the top-right without stealing focus or blocking hover/clicks elsewhere.
enum PCodeUsagePanelLayout {
    struct Placement: Equatable {
        /// Panel width in points.
        let width: CGFloat
        /// Distance from the top of the detail area.
        let topInset: CGFloat
        /// Distance from the trailing edge of the detail area.
        let trailingInset: CGFloat
        /// Maximum scrollable body height before internal scrolling kicks in.
        let maxBodyHeight: CGFloat
        /// True when the panel fits cleanly in the empty right padding beside the
        /// centered reading column (ambient rail chrome); false when it floats over
        /// content or another right-side panel (elevated card chrome).
        let isDockedInMargin: Bool
    }

    static let minWidth: CGFloat = 228
    static let idealWidth: CGFloat = 248
    static let maxWidth: CGFloat = 256
    static let trailingInset: CGFloat = 14
    static let defaultTopInset: CGFloat = 12
    /// Top inset when a right-side panel with its own top header bar (Inspector,
    /// Conductor, `/btw`, Global Browser, Task Board) is visible, keeping its header
    /// actions uncovered and clickable (Conductor and `/btw` headers run to y ≈ 51pt).
    static let clearPanelHeaderTopInset: CGFloat = 58
    static let bottomInset: CGFloat = 14
    /// Minimum visual breathing space between the transcript column's right edge
    /// and the usage panel when docked in the right margin.
    static let columnGap: CGFloat = 14
    /// Approximate combined height of the panel header, optional all-time total row,
    /// and status footer outside the scrollable provider list.
    static let chromeHeight: CGFloat = 122
    static let minBodyHeight: CGFloat = 140

    static func resolve(
        detailSize: CGSize,
        proseRightPadding: CGFloat?,
        hasRightSidePanel: Bool,
        hasRightPanelHeader: Bool = false
    ) -> Placement {
        let totalWidth = detailSize.width.isFinite && detailSize.width > 0 ? detailSize.width : 0
        let totalHeight = detailSize.height.isFinite && detailSize.height > 0 ? detailSize.height : 0
        let topInset = hasRightPanelHeader ? clearPanelHeaderTopInset : defaultTopInset
        let maxPanelWidth = totalWidth > 0 ? max(0, totalWidth - trailingInset * 2) : idealWidth

        let width: CGFloat
        let isDockedInMargin: Bool

        if !hasRightSidePanel,
           totalWidth > 0,
           let rawPadding = proseRightPadding,
           rawPadding.isFinite
        {
            let clampedPadding = min(max(0, rawPadding), totalWidth)
            let availableMargin = clampedPadding - trailingInset - columnGap
            if min(maxPanelWidth, availableMargin) >= minWidth {
                width = min(maxPanelWidth, min(maxWidth, availableMargin))
                isDockedInMargin = true
            } else {
                width = min(maxPanelWidth, idealWidth)
                isDockedInMargin = false
            }
        } else {
            width = min(maxPanelWidth, idealWidth)
            isDockedInMargin = false
        }

        let effectiveHeight = totalHeight > 0 ? totalHeight : 600
        let maxBodyHeight = max(minBodyHeight, effectiveHeight - topInset - bottomInset - chromeHeight)

        return Placement(
            width: width,
            topInset: topInset,
            trailingInset: trailingInset,
            maxBodyHeight: maxBodyHeight,
            isDockedInMargin: isDockedInMargin
        )
    }
}

/// Persistent, non-modal Plan Usage panel docked in the right margin (or floating near
/// the top-right on narrow windows / beside right-side panels). Follows the terminal's
/// theme and adapts its surface elevation so it stays calm and readable while sessions run.
struct PCodeUsageCard: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let directory: String
    var width: CGFloat = PCodeUsagePanelLayout.idealWidth
    var isDockedInMargin: Bool = true
    var maxBodyHeight: CGFloat? = nil
    let dismiss: () -> Void

    var body: some View {
        PCodeUsagePopoverView(
            usageStore: usageStore,
            activeModel: activeModel,
            directory: directory,
            width: width,
            maxBodyHeight: maxBodyHeight,
            dismiss: dismiss)
            .pcodeCardSurface(.current(ghostty.config), elevation: isDockedInMargin ? .docked : .floating)
    }
}

/// Quiet ghost icon button used inside the Usage panel header and provider rows.
private struct PCodeUsageIconButton: View {
    let systemImage: String
    let label: String
    var help: String? = nil
    var iconSize: CGFloat = 10.5
    var iconWeight: Font.Weight = .medium
    var buttonSize: CGSize = CGSize(width: 22, height: 20)
    var foregroundOpacity: Double = 0.85
    var isDisabled: Bool = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(Color.secondary.opacity(foregroundOpacity))
                .frame(width: buttonSize.width, height: buttonSize.height)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(isHovered && !isDisabled ? (isDark ? 0.09 : 0.06) : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .onHover { isHovered = $0 }
        .help(help ?? label)
        .accessibilityLabel(label)
    }
}

/// Native view displaying plan usage across all subscription providers.
struct PCodeUsagePopoverView: View {
    @ObservedObject var usageStore: PCodeUsageStore
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pcodeWindowOnScreen) private var windowOnScreen
    let activeModel: String
    let directory: String
    var width: CGFloat = PCodeUsagePanelLayout.idealWidth
    var maxBodyHeight: CGFloat? = nil
    let dismiss: () -> Void

    @State private var clock = Date()
    @AppStorage(PCodeTitleBarUsageDisplayMode.storageKey)
    private var titleBarUsageDisplayModeRaw = PCodeTitleBarUsageDisplayMode.compact.rawValue
    private static let clockTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var titleBarUsageDisplayMode: PCodeTitleBarUsageDisplayMode {
        PCodeTitleBarUsageDisplayMode.resolve(titleBarUsageDisplayModeRaw)
    }

    private var isDark: Bool { colorScheme == .dark }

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

    private var hairlineColor: Color {
        Color.primary.opacity(isDark ? 0.07 : 0.08)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 1)

            let list = VStack(alignment: .leading, spacing: 8) {
                ForEach(providers, id: \.self) { provider in
                    providerSection(provider)
                }
            }
            .padding(10)

            if let maxBodyHeight {
                ScrollView(.vertical) {
                    list
                }
                .scrollIndicators(.automatic)
                .frame(maxHeight: maxBodyHeight)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                list
            }

            if let total = usageStore.totalUsage, let amount = total.formattedAmount {
                Rectangle()
                    .fill(hairlineColor)
                    .frame(height: 1)

                totalFooter(total, amount: amount)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            } else if usageStore.totalUsage == nil, usageStore.isLoadingTotal {
                Rectangle()
                    .fill(hairlineColor)
                    .frame(height: 1)

                HStack(spacing: 6) {
                    Text("All-time API value")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 1)

            footer
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
        }
        .frame(width: width)
        .onAppear {
            clock = Date()
            usageStore.refreshAll(directory: directory, force: false)
        }
        .onChange(of: profileRefreshKey) {
            clock = Date()
            usageStore.refreshAll(directory: directory, force: false)
        }
        .onChange(of: windowOnScreen) { onScreen in
            if onScreen {
                clock = Date()
                usageStore.refreshAll(directory: directory, force: false)
            }
        }
        .onReceive(Self.clockTimer) { _ in
            guard windowOnScreen else { return }
            clock = Date()
            usageStore.refreshAll(directory: directory, force: false)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "gauge.medium")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.85))

            Text("Plan Usage")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .layoutPriority(1)

            let profile = profileStore.profile(forProject: directory)
            if !profile.isDefault {
                Text(profile.name)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
            }

            Spacer(minLength: 4)

            PCodeUsageIconButton(
                systemImage: "arrow.clockwise",
                label: "Refresh all providers",
                help: "Refresh all providers",
                iconSize: 10.5,
                iconWeight: .medium,
                isDisabled: usageStore.isRefreshingAny
            ) {
                clock = Date()
                usageStore.refreshAll(directory: directory, force: true)
            }

            PCodeUsageIconButton(
                systemImage: "xmark",
                label: "Close",
                help: "Close (⌘⇧U)",
                iconSize: 9.5,
                iconWeight: .semibold,
                action: dismiss
            )
        }
    }

    private var footer: some View {
        HStack(spacing: 5) {
            if usageStore.isRefreshingAny {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.6)
                    .frame(width: 10, height: 10)
                Text("Updating…")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.8))
            } else if let updated = PCodeUsageStyle.relativeUpdatedText(from: usageStore.latestUpdate, now: clock) {
                Circle()
                    .fill(Color.secondary.opacity(0.42))
                    .frame(width: 4.5, height: 4.5)
                Text(updated)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.76))
                    .lineLimit(1)
            } else {
                Text("Auto-refreshes")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.65))
            }

            Spacer(minLength: 6)

            Button {
                titleBarUsageDisplayModeRaw = (titleBarUsageDisplayMode == .inline
                    ? PCodeTitleBarUsageDisplayMode.compact
                    : PCodeTitleBarUsageDisplayMode.inline).rawValue
            } label: {
                Text(titleBarUsageDisplayMode == .inline ? "Compact bar" : "Expand bar")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
            }
            .buttonStyle(.plain)
            .help(
                titleBarUsageDisplayMode == .inline
                    ? "Collapse title bar usage meter into a compact pill"
                    : "Show multi-provider usage inline in the title bar"
            )

            Text("⌘⇧U")
                .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                .foregroundStyle(.secondary.opacity(0.45))
        }
    }

    private func providerSection(_ provider: String) -> some View {
        let isActive = provider == activeProvider
        let isHidden = usageStore.isHidden(provider)
        let isLoading = usageStore.loadingProviders.contains(provider)
        let usage = usageStore.displayUsage(forProvider: provider)
        let error = usageStore.errorByProvider[provider]
        let cardShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        let cardFill: Color = isActive
            ? Color.accentColor.opacity(isDark ? 0.075 : 0.05)
            : Color.primary.opacity(isDark ? 0.032 : 0.025)
        let cardBorder: Color = isActive
            ? Color.accentColor.opacity(isDark ? 0.24 : 0.18)
            : Color.primary.opacity(isDark ? 0.055 : 0.06)

        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if isActive {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 5.5, height: 5.5)
                    }

                    Text(PCodeUsageStore.displayName(for: provider))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isHidden ? Color.secondary : Color.primary.opacity(0.92))
                        .lineLimit(1)

                    if isActive {
                        Text("Active")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.accentColor.opacity(0.14))
                            )
                    }

                    Spacer(minLength: 6)

                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                    }

                    PCodeUsageIconButton(
                        systemImage: isHidden ? "eye.slash" : "eye",
                        label: isHidden
                            ? "Show \(PCodeUsageStore.displayName(for: provider)) in titlebar"
                            : "Hide \(PCodeUsageStore.displayName(for: provider)) from titlebar",
                        help: isHidden ? "Show in titlebar" : "Hide from titlebar",
                        iconSize: 10,
                        iconWeight: .regular,
                        buttonSize: CGSize(width: 20, height: 18),
                        foregroundOpacity: isHidden ? 0.55 : 0.8
                    ) {
                        usageStore.toggleHidden(provider)
                    }
                }

                if let email = usageStore.email(forProvider: provider) {
                    Text(email)
                        .font(.system(size: 10))
                        .foregroundStyle(isHidden ? Color.secondary.opacity(0.68) : Color.secondary.opacity(0.78))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(email)
                }
            }

            if let usage {
                if provider == "antigravity", let groups = usage.groups, !groups.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.name)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary.opacity(0.85))
                                ForEach(group.windows) { window in
                                    windowRow(window)
                                }
                            }
                        }
                    }
                } else if !usage.windows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(usage.windows) { window in
                            windowRow(window)
                        }
                    }
                } else {
                    Text("No limits reported for this login.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                if let error, !error.isEmpty {
                    Text("Refresh failed: \(error)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .lineLimit(2)
                }
            } else if isLoading {
                Text("Checking usage…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else if let error, !error.isEmpty {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("No usage data yet.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(cardShape.fill(cardFill))
        .overlay(
            cardShape
                .strokeBorder(cardBorder, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .opacity(isHidden ? 0.72 : 1.0)
    }

    private func windowRow(_ window: PCodeUsageWindow) -> some View {
        let ratio = window.fillRatio
        let resetText = window.resetDescription(now: clock)
        let detailText = window.spendDescription ?? window.apiEquivalentDescription(now: clock)

        return VStack(alignment: .leading, spacing: 4.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.popoverLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(window.isEstimated ? "~\(window.usedPercent)%" : "\(window.usedPercent)%")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(PCodeUsageStyle.panelValueColor(for: window, now: clock))
            }

            GeometryReader { geo in
                let barWidth = geo.size.width
                let fillWidth = ratio > 0 ? max(3, barWidth * ratio) : 0
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(isDark ? 0.11 : 0.09))
                    if fillWidth > 0 {
                        Capsule(style: .continuous)
                            .fill(PCodeUsageStyle.barFillColor(for: window, now: clock))
                            .frame(width: fillWidth)
                            .animation(PCodeMotion.disclosure(reduceMotion: reduceMotion), value: ratio)
                    }
                    // Where even spending would be by now: fill short of the tick is
                    // headroom, fill past it is burning faster than the window allows.
                    if let expected = window.evenPacePercent(now: clock) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.68))
                            .frame(width: 1.5, height: 9)
                            .offset(x: min(barWidth - 1.5, max(0, barWidth * expected / 100 - 0.75)))
                    }
                }
                .frame(height: geo.size.height)
            }
            .frame(height: 5)

            if resetText != nil || detailText != nil {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if let resetText {
                        Text(resetText)
                            .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                            .foregroundStyle(.secondary.opacity(0.76))
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    if resetText != nil && detailText != nil {
                        Spacer(minLength: 6)
                    }
                    if let detailText {
                        Text(detailText)
                            .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                            .foregroundStyle(.secondary.opacity(0.76))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        // On the whole row: the 5pt bar alone is too thin a hover target.
        .contentShape(Rectangle())
        .help(window.rowTooltip(now: clock))
        .accessibilityElement(children: .combine)
        .accessibilityHint(window.rowTooltip(now: clock))
    }

    private func totalFooter(_ total: PCodeUsageTotal, amount: String) -> some View {
        let tip = total.tooltip()
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("All-time API value")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Text(amount)
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(1)
            }

            if let subtitle = total.subtitle() {
                Text(subtitle)
                    .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.76))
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
