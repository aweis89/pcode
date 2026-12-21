import SwiftUI

/// Color helper shared by the titlebar usage toggle and the Plan Usage meters.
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

/// One recently used provider's windows, the input to `PCodeTitleBarCompactSummary`.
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


/// The most urgent window on the active (else first recent) provider, which colors the
/// titlebar usage toggle.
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
                        .frame(width: 1.5, height: geo.size.height + 4)
                        .offset(x: max(0, min(width - 1.5, width * tick - 0.75)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Title-bar toggle for the Plan Usage panel. The panel is the meter; the icon only
/// takes the warning color while the active plan runs ahead of pace. With no subscription
/// signed in it steps aside (⇧⌘U still opens the panel), staying while the panel is open
/// so it can close it.
struct PCodeTitleBarUsageButton: View {
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let clock: Date
    @Binding var isPopoverPresented: Bool

    private var summary: PCodeTitleBarCompactSummary? {
        PCodeTitleBarCompactSummary.make(
            entries: PCodeTitleBarUsageEntry.recent(store: usageStore, activeModel: activeModel, now: clock),
            now: clock)
    }

    var body: some View {
        if usageStore.hasSignedInPlan || isPopoverPresented {
            gauge
        } else {
            // A zero-size stand-in keeps the title bar layout's slots in place.
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private var gauge: some View {
        // Stale numbers neither raise nor clear a warning.
        let summary = summary.flatMap { $0.isStale ? nil : $0 }
        let tint: Color? = switch summary?.pace ?? .onTrack {
        case .wellOver: .red
        case .over: .orange
        case .onTrack: nil
        }
        return Button {
            isPopoverPresented.toggle()
        } label: {
            Image(systemName: "gauge.medium")
                .font(PCodeChromeStyle.titleBarIconFont)
                .frame(width: PCodeChromeStyle.titleBarIconWidth, height: PCodeChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeTitleBarButtonStyle(
            active: isPopoverPresented, accented: tint != nil, tint: tint ?? .accentColor))
        .help(help(summary))
        .accessibilityLabel("Plan usage")
        .accessibilityValue(help(summary))
    }

    private func help(_ summary: PCodeTitleBarCompactSummary?) -> String {
        let shortcut = "Plan usage (" + (PCodeShortcutAction.usage.hint.map { "\($0) / " } ?? "") + "/usage)"
        guard let summary, summary.pace != .onTrack else { return shortcut }
        return "\(summary.providerShortName) \(summary.window.popoverLabel): \(summary.valueText) used\n\(shortcut)"
    }
}

/// The drawer hangs from the title bar into the trailing margin beside the transcript
/// column, narrow enough to leave open: only prose that overhangs the column runs under it.
enum PCodeUsagePanelLayout {
    struct Placement: Equatable {
        let width: CGFloat
        let topInset: CGFloat
        let maxBodyHeight: CGFloat
        /// Hanging straight off the title bar (in its color) rather than floating lower.
        var attached: Bool { topInset == 0 }
    }

    static let idealWidth: CGFloat = 104
    static let defaultTopInset: CGFloat = 0
    /// Top inset when a right-side panel with its own top header bar (Inspector,
    /// Conductor, `/btw`, Global Browser, Task Board) is visible, keeping its header
    /// actions uncovered and clickable (Conductor and `/btw` headers run to y ≈ 51pt).
    static let clearPanelHeaderTopInset: CGFloat = 58
    static let bottomInset: CGFloat = 14
    /// The meter list's own vertical padding.
    static let chromeHeight: CGFloat = 14
    static let minBodyHeight: CGFloat = 60

    static func resolve(
        detailSize: CGSize,
        hasRightPanelHeader: Bool = false
    ) -> Placement {
        let totalWidth = detailSize.width.isFinite && detailSize.width > 0 ? detailSize.width : 0
        let totalHeight = detailSize.height.isFinite && detailSize.height > 0 ? detailSize.height : 0
        let topInset = hasRightPanelHeader ? clearPanelHeaderTopInset : defaultTopInset
        let width = totalWidth > 0 ? min(totalWidth, idealWidth) : idealWidth
        let effectiveHeight = totalHeight > 0 ? totalHeight : 600
        let maxBodyHeight = max(minBodyHeight, effectiveHeight - topInset - bottomInset - chromeHeight)

        return Placement(width: width, topInset: topInset, maxBodyHeight: maxBodyHeight)
    }
}

struct PCodeUsageCard: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let directory: String
    var width: CGFloat = PCodeUsagePanelLayout.idealWidth
    var maxBodyHeight: CGFloat? = nil
    /// Continue the title bar: its color, flush to its bottom and the window's right edge,
    /// with only the bottom-leading corner rounded. Otherwise a docked card.
    var attached = false
    let dismiss: () -> Void

    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    var body: some View {
        let panel = PCodeUsagePopoverView(
            usageStore: usageStore,
            activeModel: activeModel,
            directory: directory,
            width: width,
            maxBodyHeight: maxBodyHeight,
            dismiss: dismiss)
        let style = PCodeCardStyle.current(ghostty.config)
        if attached {
            let palette = style.palette
            let radius = PCodeFloatingCard.cornerRadius
            let shape = UnevenRoundedRectangle(bottomLeadingRadius: radius)
            let isDark = palette.colorScheme == .dark
            panel
                .environment(\.pcodeCardStyle, style)
                .foregroundStyle(palette.foreground.color, palette.secondary.color, palette.tertiary.color)
                .background(PCodeChromeStyle.frameBackground(for: NSColor(surfaceColors.background)))
                .clipShape(shape)
                // Hairline only where it meets the content, never against the title bar.
                .overlay(
                    PCodeBottomLeadingEdge(radius: radius)
                        .stroke(PCodeChromeStyle.panelBorderColor(isDark: isDark), lineWidth: 1)
                        .allowsHitTesting(false))
                .shadow(color: .black.opacity(isDark ? 0.22 : 0.07), radius: 6, x: -1, y: 2)
                .environment(\.colorScheme, palette.colorScheme)
        } else {
            panel.pcodeCardSurface(style, elevation: .docked, flushTrailing: true)
        }
    }
}

/// The leading and bottom edges of a rect whose bottom-leading corner is rounded: the
/// border of a panel hanging from the title bar against the window's trailing edge.
private struct PCodeBottomLeadingEdge: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let inset = rect.insetBy(dx: 0.5, dy: 0.5)
        var path = Path()
        path.move(to: CGPoint(x: inset.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: inset.minX, y: inset.maxY - radius))
        path.addArc(tangent1End: CGPoint(x: inset.minX, y: inset.maxY),
                    tangent2End: CGPoint(x: inset.minX + radius, y: inset.maxY), radius: radius)
        path.addLine(to: CGPoint(x: rect.maxX, y: inset.maxY))
        return path
    }
}

/// Slim plan usage meters: per plan, a name and one thin bar per limit window, in the
/// style of the composer's context meter. Pace, budget, forecast and reset details live
/// in each row's tooltip; refresh, profile and provider choices in the context menu.
struct PCodeUsagePopoverView: View {
    @ObservedObject var usageStore: PCodeUsageStore
    /// Redraw the close hint when the user rebinds its shortcut.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pcodeWindowOnScreen) private var windowOnScreen
    let activeModel: String
    let directory: String
    var width: CGFloat = PCodeUsagePanelLayout.idealWidth
    var maxBodyHeight: CGFloat? = nil
    let dismiss: () -> Void

    @State private var clock = Date()
    @State private var isHovered = false
    @AppStorage("pcode.usageShowAntigravityClaudeGPT") private var showAntigravityClaudeGPT = false
    @AppStorage("PCodeUsagePinnedProfile") private var pin = ""
    private static let clockTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var sessionProfile: PCodeProfile { profileStore.profile(forProject: directory) }
    private var pinnedProfile: PCodeProfile? { profileStore.profiles.first { $0.id.uuidString == pin } }
    private var profile: PCodeProfile { pinnedProfile ?? sessionProfile }
    private var followsSession: Bool { profile.id == sessionProfile.id }
    private var bucket: PCodeUsageStore.ProfileBucket { usageStore.displayBucket(for: profile.id) }
    private var loading: Set<String> { usageStore.loadingProviders(for: profile.id) }
    private var profileRefreshKey: String { "\(profile.id):\(directory)" }

    private func refresh(force: Bool = false) {
        if !pin.isEmpty && pinnedProfile == nil { pin = "" }
        clock = Date()
        usageStore.refreshDrawer(profileID: profile.id, directory: directory, force: force)
    }

    private func error(_ provider: String) -> String? {
        bucket.errorByProvider[provider].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Providers with something to show, or loading their first numbers. One you are not
    /// logged in to stays out of the way; hidden ones come back from the context menu.
    private var providers: [String] {
        usageStore.popoverProviders.filter { provider in
            if bucket.usageByProvider[provider] != nil || loading.contains(provider) { return true }
            guard let error = error(provider) else { return false }
            return !PCodeUsageStore.isLoggedOutError(error)
        }
    }

    private struct Plan: Identifiable {
        let id: String
        let title: String
        let windows: [PCodeUsageWindow]
        let isActive: Bool
    }

    /// One plan per provider, except Antigravity's per-family quota groups.
    private func plans(for provider: String, usage: PCodeProviderUsage) -> [Plan] {
        let providerActive = followsSession && provider == PCodeUsageStore.provider(forModel: activeModel)
        let name = PCodeUsageStore.shortName(for: provider)
        guard provider == "antigravity", let groups = usage.groups, !groups.isEmpty else {
            return [Plan(id: provider, title: name, windows: usage.windows, isActive: providerActive)]
        }
        let activeGroup = providerActive ? usage.group(forModel: activeModel)?.id : nil
        // The session's own quota group shows even while Claude / GPT groups are folded away.
        let shown = groups.filter { showAntigravityClaudeGPT || !$0.isClaudeOrGPT || $0.id == activeGroup }
        return shown.map { group in
            // "Gemini models" -> "AGY Gemini": the suffix only costs width.
            let family = group.name.replacingOccurrences(
                of: #"\s+models?$"#, with: "", options: [.regularExpression, .caseInsensitive])
            return Plan(id: "\(provider)/\(group.id)", title: "\(name) \(family)",
                 windows: group.windows, isActive: group.id == activeGroup)
        }
    }

    var body: some View {
        let list = VStack(alignment: .leading, spacing: 7) {
            if profile.id != PCodeProfile.defaultID || pinnedProfile != nil {
                Label(profile.name, systemImage: pinnedProfile == nil ? "person.crop.circle" : "pin.fill")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(pinnedProfile == nil ? "Usage for \(profile.name)" : "Pinned to \(profile.name)")
            }
            let providers = providers
            if providers.isEmpty {
                if usageStore.popoverProviders.isEmpty {
                    caption("All plans hidden")
                        .help("Right-click to show providers again.")
                } else {
                    caption("No plan usage")
                        .help("No shown provider is signed in. Log in with /login, or right-click to show hidden providers.")
                }
            }
            ForEach(providers, id: \.self) { provider in
                providerSection(provider)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(width: width, alignment: .leading)

        Group {
            if let maxBodyHeight {
                ScrollView(.vertical) { list }
                    .scrollIndicators(.never)
                    .frame(maxHeight: maxBodyHeight)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                list
            }
        }
        .overlay(alignment: .topTrailing) {
            // Faded rather than removed, so VoiceOver can still reach it.
            closeButton
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
        }
        .onHover { isHovered = $0 }
        .contextMenu { menu }
        .onAppear { refresh() }
        .onChange(of: profileRefreshKey) { refresh() }
        .onChange(of: profileStore.profiles) {
            if pinnedProfile == nil && !pin.isEmpty { pin = "" }
        }
        .onChange(of: windowOnScreen) { _, onScreen in
            if onScreen { refresh() }
        }
        .onReceive(Self.clockTimer) { _ in
            if windowOnScreen { refresh() }
        }
    }

    private var closeButton: some View {
        Button(action: dismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 15, height: 15)
                .background(Circle().fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(4)
        .help(PCodeShortcutAction.usage.help("Close"))
        .accessibilityLabel("Close Plan Usage")
    }

    @ViewBuilder private var menu: some View {
        Button("Refresh") { refresh(force: true) }
            .disabled(!loading.isEmpty)
        if !loading.isEmpty {
            Text("Updating…")
        } else if let updated = PCodeUsageStyle.relativeUpdatedText(
            from: bucket.lastUpdatedByProvider.values.max(), now: clock) {
            Text(updated)
        }
        Divider()
        Picker("Profile", selection: $pin) {
            Text("Auto (\(sessionProfile.name))").tag("")
            Divider()
            ForEach(profileStore.profiles) { item in
                Text(item.name).tag(item.id.uuidString)
            }
        }
        Divider()
        ForEach(PCodeUsageStore.orderedProviders, id: \.self) { provider in
            Toggle(PCodeUsageStore.displayName(for: provider), isOn: Binding(
                get: { !usageStore.isHidden(provider) },
                set: { _ in usageStore.toggleHidden(provider) }))
        }
        if bucket.usageByProvider["antigravity"]?.groups?.contains(where: \.isClaudeOrGPT) == true {
            Toggle("Antigravity Claude / GPT", isOn: $showAntigravityClaudeGPT)
        }
        Divider()
        Button("Close", action: dismiss)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(text)
    }

    @ViewBuilder
    private func providerSection(_ provider: String) -> some View {
        let stale = usageStore.isStale(provider: provider, profileID: profile.id, now: clock)
        let isLoading = loading.contains(provider)
        let error = error(provider)
        if let usage = bucket.usageByProvider[provider] {
            ForEach(plans(for: provider, usage: usage)) { plan in
                VStack(alignment: .leading, spacing: 4) {
                    planHeader(plan.title, isActive: plan.isActive, isLoading: isLoading,
                               error: error, email: bucket.emailByProvider[provider] ?? usage.displayEmail)
                    if plan.windows.isEmpty {
                        caption("No limits reported")
                    }
                    ForEach(plan.windows) { window in
                        meterRow(window, stale: stale)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                planHeader(PCodeUsageStore.shortName(for: provider), isActive: false,
                           isLoading: isLoading, error: nil, email: nil)
                caption(error ?? (isLoading ? "Checking usage…" : "No usage data yet"))
            }
        }
    }

    private func planHeader(_ title: String, isActive: Bool, isLoading: Bool, error: String?, email: String?)
        -> some View
    {
        HStack(spacing: 4) {
            if isActive {
                Circle().fill(Color.accentColor).frame(width: 4.5, height: 4.5)
                    .accessibilityLabel("Active")
            }
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(isActive ? Color.primary.opacity(0.85) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if isLoading {
                ProgressView().controlSize(.mini).scaleEffect(0.5).frame(width: 8, height: 8)
            } else if let error {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .help("Refresh failed: \(error)")
            }
        }
        .help(email ?? title)
    }

    private func meterRow(_ window: PCodeUsageWindow, stale: Bool) -> some View {
        let warning = PCodeUsageStyle.warningInk(for: window, now: clock, scheme: colorScheme)
        let tooltip = window.meterTooltip(now: clock, stale: stale)
        let label = Text(window.meterLabel).foregroundStyle(.secondary)
        let value = Text(window.titleBarValue(verbose: false))
            .fontWeight(.semibold)
            .foregroundStyle(warning ?? .primary)
        return VStack(alignment: .leading, spacing: 2.5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    label
                    value
                    Spacer(minLength: 2)
                    if let left = window.meterTimeLeft(now: clock) {
                        Text(left).foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 4) {
                    label
                    value
                    Spacer(minLength: 0)
                }
                value
            }
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .lineLimit(1)
            UsageTrack(window: window, now: clock).frame(height: 3)
        }
        .opacity(stale ? 0.65 : 1)
        // On the whole row: the 3pt bar alone is too thin a hover target.
        .contentShape(Rectangle())
        .help(tooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.popoverLabel)
        .accessibilityValue(tooltip)
    }
}
