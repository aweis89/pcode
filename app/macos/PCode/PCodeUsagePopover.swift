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

    // The excess can be only a few pixels wide. Repeat its warning on the value,
    // using darker inks in light mode so small text stays legible over the fill.
    static func warningInk(for window: PCodeUsageWindow, now: Date, scheme: ColorScheme) -> Color? {
        switch pace(for: window, now: now) {
        case .wellOver:
            return scheme == .dark ? Color(red: 1, green: 0.55, blue: 0.52) : Color(red: 0.68, green: 0.05, blue: 0.08)
        case .over:
            return scheme == .dark ? .orange : Color(red: 0.55, green: 0.28, blue: 0)
        case .onTrack: return nil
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

    @MainActor
    static func recent(store usageStore: PCodeUsageStore, activeModel: String, now clock: Date) -> [Self] {
        let activeProvider = PCodeUsageStore.provider(forModel: activeModel)
        return usageStore.recentProviders(activeModel: activeModel, now: clock).compactMap { provider in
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
    let provider: String
    let window: PCodeUsageWindow
    var valueText: String { window.titleBarValue(verbose: true) }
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
              let firstWindow = primary.windows.first(where: { !$0.hasReset(now: now) }) ?? primary.windows.first
        else { return nil }

        // Surface the most urgent window on the active provider (falling back to the first).
        var chosen = firstWindow
        var chosenPace = PCodeUsageStyle.pace(for: firstWindow, now: now)
        for window in primary.windows where !window.hasReset(now: now) {
            let pace = PCodeUsageStyle.pace(for: window, now: now)
            let exhausted = window.isAtLimit && !window.hasReset(now: now)
            let chosenExhausted = chosen.isAtLimit && !chosen.hasReset(now: now)
            if (exhausted && !chosenExhausted) || severity(of: pace) > severity(of: chosenPace) {
                chosen = window
                chosenPace = pace
            }
        }
        return PCodeTitleBarCompactSummary(
            providerShortName: primary.shortName,
            provider: primary.provider,
            window: chosen,
            pace: chosenPace,
            isStale: primary.isStale
        )
    }

}

/// The panel uses the full allowance as the scale, never the current pace.
struct PCodeUsageMeter {
    let used: Double
    let tick: Double?
    let warningStart: Double
    let warningColor: Color

    init(_ window: PCodeUsageWindow, now: Date) {
        used = window.fillRatio
        tick = window.evenPacePercent(now: now).map { $0 / 100 }
        let pace = PCodeUsageStyle.pace(for: window, now: now)
        if pace == .onTrack {
            warningColor = .clear
            warningStart = used
        } else {
            warningColor = pace == .over ? .orange : .red
            warningStart = window.isAtLimit ? 0 : min(used, tick ?? 0)
        }
    }
}

private struct UsageTrack: View {
    let window: PCodeUsageWindow
    let now: Date

    var body: some View {
        let meter = PCodeUsageMeter(window, now: now)
        GeometryReader { geo in
            let width = geo.size.width
            let end = meter.used > 0 ? max(2, width * meter.used) : 0
            let split = meter.warningStart == meter.used ? end : width * meter.warningStart
            ZStack(alignment: .leading) {
                Color.primary.opacity(0.07)
                Color.blue.opacity(0.82).frame(width: split)
                meter.warningColor
                    .opacity(0.90)
                    .frame(width: max(0, end - split)).offset(x: split)
            }
            .clipShape(Capsule())
            .overlay(alignment: .leading) {
                if let tick = meter.tick {
                    Capsule().fill(Color.primary.opacity(0.8))
                        .frame(width: 1.5, height: 9)
                        .offset(x: max(0, min(width - 1.5, width * tick - 0.75)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Clickable titlebar pill showing a single compact usage indicator by default (opening
/// the Plan Usage card on click), with an option to expand the multi-provider meter inline.
struct PCodeTitleBarUsageButton: View {
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let clock: Date
    @Binding var isPopoverPresented: Bool
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage(PCodeTitleBarUsageDisplayMode.storageKey)
    private var displayModeRaw = PCodeTitleBarUsageDisplayMode.compact.rawValue
    @State private var isHovered = false

    private var displayMode: PCodeTitleBarUsageDisplayMode {
        PCodeTitleBarUsageDisplayMode.resolve(displayModeRaw)
    }

    private var entries: [PCodeTitleBarUsageEntry] {
        PCodeTitleBarUsageEntry.recent(store: usageStore, activeModel: activeModel, now: clock)
    }

    private var compactSummary: PCodeTitleBarCompactSummary? {
        PCodeTitleBarCompactSummary.make(entries: entries, now: clock)
    }

    var body: some View {
        HStack(spacing: 4) {
            PCodeUsageRoutingControl(inTitleBar: true)
            usageButton
        }
    }

    private var usageButton: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            Group {
                if entries.isEmpty {
                    compactIconLabel
                } else if displayMode == .compact, let summary = compactSummary {
                    ViewThatFits(in: .horizontal) {
                        compactPillLabel(summary)
                        meterLabel(summary.window, verbose: false, valueOnly: true)
                            .opacity(summary.isStale ? 0.65 : 1)
                        compactIconLabel.padding(.horizontal, 5)
                    }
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
            .padding(.horizontal, entries.isEmpty ? 7 : displayMode == .compact ? 0 : 5)
            .padding(.vertical, entries.isEmpty ? 2.5 : 1)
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
        .help(usageHelp)
        .accessibilityLabel("Plan usage")
        .accessibilityValue(usageHelp)
    }

    private var usageHelp: String {
        guard let summary = compactSummary else { return "Plan usage (⌘⇧U / /usage)" }
        let window = summary.window
        return ["\(summary.providerShortName) · \(window.popoverLabel) · \(summary.valueText)",
                window.resetDescription(now: clock), window.paceDescription(now: clock),
                summary.isStale ? "Stale usage" : nil, "Plan usage (⌘⇧U / /usage)"]
            .compactMap { $0 }.joined(separator: "\n")
    }

    private func compactPillLabel(_ summary: PCodeTitleBarCompactSummary) -> some View {
        meterLabel(summary.window, verbose: true)
            .opacity(summary.isStale ? 0.65 : 1)
    }

    private func meterLabel(_ window: PCodeUsageWindow, verbose: Bool, valueOnly: Bool = false) -> some View {
        HStack(spacing: 4) {
            if !valueOnly, let label = window.titleBarLabel {
                Text(label)
                    .foregroundStyle(.primary.opacity(0.78))
            }
            Text(window.titleBarValue(verbose: verbose) + (window.isSpendLimit ? "" : " used"))
                .fontWeight(.semibold)
                .foregroundStyle(PCodeUsageStyle.warningInk(for: window, now: clock, scheme: colorScheme) ?? .primary)
            if !valueOnly, let remaining = window.titleBarTimeLeft(now: clock) {
                Text("· \(remaining)").foregroundStyle(.primary.opacity(0.78))
            }
        }
        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
        .padding(.horizontal, 6)
        .frame(minWidth: window.isSpendLimit ? 86 : 68, minHeight: 17)
        .lineLimit(1)
        .fixedSize()
        .help(window.rowTooltip(now: clock))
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

            ForEach(entry.windows) { window in
                meterLabel(window, verbose: verbose)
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

/// Both entry points change the same global policy, independent of the focused pane.
private struct PCodeUsageRoutingControl: View {
    let inTitleBar: Bool
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    @State private var configuring = false

    var body: some View {
        Group {
            if inTitleBar {
                quickMenu
            } else {
                panelSection
            }
        }
        .sheet(isPresented: $configuring) {
            VStack(alignment: .trailing, spacing: 16) {
                ScrollView {
                    PCodeImplementationRoutingSettings()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Done") { configuring = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(width: 560, height: 460)
        }
    }

    private var modePicker: some View {
        // Segmented pickers don't always honor disabled individual options on macOS.
        let selection = Binding(
            get: { routing.mode },
            set: { mode in
                if mode == "off" || routing.canEnable { routing.mode = mode }
            })
        return Picker("Implementation Routing", selection: selection) {
            Text("Off").tag("off")
            Text("Manual").tag("manual").disabled(!routing.canEnable)
            Text("Auto").tag("auto").disabled(!routing.canEnable)
        }
        .labelsHidden()
        .disabled(!routing.canEnable && routing.mode == "off")
    }

    private var quickMenu: some View {
        let active = routing.mode != "off"
        return Menu {
            Text("Implementation Routing · All Sessions")
            modePicker.pickerStyle(.inline)
            Divider()
            Button("Configure…") { configuring = true }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "arrow.triangle.branch")
                if active {
                    Text(routing.mode == "auto" ? "A" : "M")
                }
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(active ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        // AppKit sizes the menu to the native label. Reserve both glyphs even when off.
        .frame(width: 38, height: 20)
        .help("Implementation Routing: \(routing.mode.capitalized) · All sessions\n\(routing.summary)")
        .accessibilityLabel("Implementation Routing for all sessions")
        .accessibilityValue(routing.mode.capitalized)
    }

    private var panelSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("Implementation Routing").fontWeight(.semibold)
                Spacer(minLength: 0)
                Button("Configure…") { configuring = true }
                    .buttonStyle(.link)
            }
            Text("Applies to all existing and new sessions.")
                .foregroundStyle(.secondary)
            modePicker.pickerStyle(.segmented).controlSize(.small)
            Text(routing.summary)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 10.5))
    }
}

/// Native view displaying plan usage across all subscription providers.
struct PCodeUsagePopoverView: View {
    @ObservedObject var usageStore: PCodeUsageStore
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @Environment(\.colorScheme) private var colorScheme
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
                PCodeUsageRoutingControl(inTitleBar: false)
                Divider()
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
                    Text("Estimated API value · all time")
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
        let stale = usageStore.isStale(provider: provider, now: clock)
        let summary = PCodeTitleBarCompactSummary.make(
            entries: PCodeTitleBarUsageEntry.recent(store: usageStore, activeModel: activeModel, now: clock),
            now: clock)
        let selected = summary?.provider == provider ? summary?.window : nil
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
                        .help(usageStore.email(forProvider: provider) ?? PCodeUsageStore.displayName(for: provider))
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

                if stale && usage != nil {
                    Text("Stale usage").font(.caption2).foregroundStyle(.secondary)
                }
            }

            if let usage {
                if provider == "antigravity", let groups = usage.groups, !groups.isEmpty {
                    let model = usageStore.usageModel(forProvider: provider, activeModel: activeModel)
                    let selectedGroup = usage.group(forModel: model)?.id
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.name)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary.opacity(0.85))
                                ForEach(group.windows) { window in
                                    windowRow(window, selected: group.id == selectedGroup && selected == window, stale: stale)
                                }
                            }
                        }
                    }
                } else if !usage.windows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(usage.windows) { window in
                            windowRow(window, selected: selected == window, stale: stale)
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

    private func windowRow(_ window: PCodeUsageWindow, selected: Bool, stale: Bool) -> some View {
        let warning = PCodeUsageStyle.warningInk(for: window, now: clock, scheme: colorScheme)
        let resetText = window.resetDescription(now: clock)
        let detailText = window.spendDescription ?? window.apiEquivalentDescription(now: clock)

        return VStack(alignment: .leading, spacing: 4.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if selected {
                    Capsule().fill(Color.accentColor).frame(width: 3, height: 10)
                        .accessibilityLabel("Shown in compact meter")
                }
                Text(window.popoverLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("\(window.isEstimated ? "~" : "")\(window.usedPercent)% used")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .fixedSize()
                    .foregroundStyle(warning ?? .primary)
            }

            UsageTrack(window: window, now: clock).frame(height: 5)

            VStack(alignment: .leading, spacing: 2) {
                let pace = window.paceDescription(now: clock)?.replacingOccurrences(of: "even pace", with: "pace")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        if let pace { Text(pace).foregroundStyle(warning ?? .secondary) }
                        if let resetText { Spacer(minLength: 0); Text(resetText) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if let pace { Text(pace).foregroundStyle(warning ?? .secondary) }
                        if let resetText { Text(resetText) }
                    }
                }
                if !stale {
                    if let budget = window.budgetDescription(now: clock) { Text(budget) }
                    if let forecast = window.forecastDescription(now: clock) {
                        Text(forecast).foregroundStyle(warning ?? .secondary)
                    }
                }
                if let detailText { Text(detailText) }
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .opacity(stale ? 0.65 : 1)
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
                Text("Estimated API value · all time")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 6)

                Text(amount)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .fixedSize()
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
