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

    // Refined warning inks that stay crisp on both light and dark card surfaces.
    static func warningInk(for window: PCodeUsageWindow, now: Date, scheme: ColorScheme) -> Color? {
        switch pace(for: window, now: now) {
        case .wellOver:
            return scheme == .dark
                ? Color(red: 0.98, green: 0.46, blue: 0.44)
                : Color(red: 0.75, green: 0.14, blue: 0.16)
        case .over:
            return scheme == .dark
                ? Color(red: 0.98, green: 0.68, blue: 0.28)
                : Color(red: 0.68, green: 0.36, blue: 0.02)
        case .onTrack: return nil
        }
    }

    static func warningFillGradient(for pace: PCodeUsagePace, scheme: ColorScheme) -> LinearGradient {
        let dark = scheme == .dark
        let colors: [Color] = switch pace {
        case .wellOver:
            dark
                ? [Color(red: 0.94, green: 0.36, blue: 0.35), Color(red: 1.0, green: 0.48, blue: 0.45)]
                : [Color(red: 0.80, green: 0.19, blue: 0.20), Color(red: 0.90, green: 0.28, blue: 0.28)]
        case .over:
            dark
                ? [Color(red: 0.93, green: 0.56, blue: 0.18), Color(red: 0.99, green: 0.70, blue: 0.28)]
                : [Color(red: 0.80, green: 0.44, blue: 0.05), Color(red: 0.92, green: 0.56, blue: 0.12)]
        case .onTrack:
            [.clear, .clear]
        }
        return LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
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
    let pace: PCodeUsagePace
    let warningStart: Double
    let warningColor: Color

    init(_ window: PCodeUsageWindow, now: Date) {
        used = window.fillRatio
        tick = window.evenPacePercent(now: now).map { $0 / 100 }
        let pace = PCodeUsageStyle.pace(for: window, now: now)
        self.pace = pace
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
    let isActivePlan: Bool
    let trackHeight: CGFloat
    let haloColor: Color

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var accentColor: Color {
        cardStyle?.palette.accent.color ?? Color.accentColor
    }

    var body: some View {
        let meter = PCodeUsageMeter(window, now: now)
        let isDark = colorScheme == .dark
        let overPace = meter.pace != .onTrack
        let baseOpacity: Double = overPace
            ? (isDark ? 0.42 : 0.36)
            : (isActivePlan ? (isDark ? 0.90 : 0.85) : (isDark ? 0.62 : 0.56))
        let baseFill = LinearGradient(
            colors: [accentColor.opacity(baseOpacity * 0.82), accentColor.opacity(baseOpacity)],
            startPoint: .leading,
            endPoint: .trailing)

        GeometryReader { geo in
            let width = geo.size.width
            let end = meter.used > 0 ? max(trackHeight, width * meter.used) : 0
            let split = meter.warningStart == meter.used ? end : width * meter.warningStart
            let excessWidth = max(0, end - split)

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.095 : 0.08))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.primary.opacity(isDark ? 0.06 : 0.055), lineWidth: 0.5))

                if split > 0 {
                    Rectangle()
                        .fill(baseFill)
                        .frame(width: split)
                }

                if excessWidth > 0, overPace {
                    Rectangle()
                        .fill(PCodeUsageStyle.warningFillGradient(for: meter.pace, scheme: colorScheme))
                        .frame(width: excessWidth)
                        .offset(x: split)
                }
            }
            .frame(height: trackHeight)
            .clipShape(Capsule(style: .continuous))
            .overlay(alignment: .leading) {
                if let tick = meter.tick {
                    let markerWidth: CGFloat = 2
                    let markerHeight = trackHeight + 3
                    let tickX = max(1, min(width - markerWidth - 1, width * tick - markerWidth / 2))
                    let tickInk: Color = overPace
                        ? Color.primary.opacity(isDark ? 0.94 : 0.88)
                        : Color.primary.opacity(isDark ? 0.58 : 0.48)
                    ZStack {
                        Capsule(style: .continuous)
                            .fill(haloColor)
                            .frame(width: markerWidth + 2, height: markerHeight + 2)
                        Capsule(style: .continuous)
                            .fill(tickInk)
                            .frame(width: markerWidth, height: markerHeight)
                    }
                    .offset(x: tickX - 1)
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: trackHeight + 5)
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
            PCodeTitleBarPillLabel(symbol: "gauge.medium", title: "Usage")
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

/// The panel rests cleanly inset inside the trailing margin beside the transcript
/// column, growing with that margin without crowding the prose so it can stay open.
enum PCodeUsagePanelLayout {
    struct Placement: Equatable {
        let width: CGFloat
        let maxBodyHeight: CGFloat
        /// Gentle scale factor across panel widths: keeps type crisp while letting bars grow.
        let scale: CGFloat
    }

    static let minWidth: CGFloat = 128
    static let maxWidth: CGFloat = 236
    static let maxScale: CGFloat = 1.12
    /// Inset from the chat canvas's top and trailing edges so the card floats concentrically.
    static let edgeInset: CGFloat = 10
    /// How much of the margin the panel takes; the rest keeps it clear of the text.
    static let marginFraction: CGFloat = 0.85
    static let bottomInset: CGFloat = 14
    /// Header height plus list padding above the scrolling body.
    static let chromeHeight: CGFloat = 34
    static let minBodyHeight: CGFloat = 60

    /// The empty space right of a `proseWidth` column centered in a `columnWidth` session.
    static func margin(columnWidth: CGFloat, proseWidth: CGFloat) -> CGFloat {
        max(0, (columnWidth - proseWidth) / 2)
    }

    static func resolve(detailSize: CGSize, margin: CGFloat, trailingInset: CGFloat = 0) -> Placement {
        let totalWidth = detailSize.width.isFinite && detailSize.width > 0 ? detailSize.width : 0
        let totalHeight = detailSize.height.isFinite && detailSize.height > 0 ? detailSize.height : 0
        let fitted = min(maxWidth, max(minWidth, (margin * marginFraction).rounded(.down)))
        let maxUsableWidth = max(0, totalWidth - max(0, trailingInset))
        let width = totalWidth > 0 ? min(maxUsableWidth, fitted) : minWidth
        let growth = max(0, width - minWidth) / (maxWidth - minWidth)
        let effectiveHeight = totalHeight > 0 ? totalHeight : 600
        let maxBodyHeight = max(minBodyHeight, effectiveHeight - edgeInset - bottomInset - chromeHeight)
        return Placement(width: width, maxBodyHeight: maxBodyHeight, scale: 1 + growth * (maxScale - 1))
    }
}

struct PCodeUsageCard: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var usageStore: PCodeUsageStore
    let activeModel: String
    let directory: String
    let placement: PCodeUsagePanelLayout.Placement
    let dismiss: () -> Void

    /// A quiet docked card inset cleanly inside the top-right corner of the pane,
    /// sharing `PCodeFloatingCard`'s palette and elevation language.
    var body: some View {
        let style = PCodeCardStyle.current(ghostty.config)
        let palette = style.palette
        let radius: CGFloat = 11
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let isDark = palette.colorScheme == .dark
        let fill = palette.fill(.docked).color
        let shadow = PCodeFloatingCard.shadow(isLight: palette.isLight, elevation: .docked)
        let borderGradient = LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.115), Color.white.opacity(0.05)]
                : [Color.black.opacity(0.085), Color.black.opacity(0.11)],
            startPoint: .top,
            endPoint: .bottom)

        PCodeUsagePopoverView(
            usageStore: usageStore,
            activeModel: activeModel,
            directory: directory,
            placement: placement,
            surfaceColor: fill,
            dismiss: dismiss)
            .environment(\.pcodeCardStyle, style)
            .foregroundStyle(palette.foreground.color, palette.secondary.color, palette.tertiary.color)
            .background(fill)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(borderGradient, lineWidth: 1)
                    .allowsHitTesting(false))
            .background(
                shape
                    .fill(fill)
                    .shadow(color: .black.opacity(shadow.opacity), radius: shadow.radius, x: 0, y: shadow.y))
            .environment(\.colorScheme, palette.colorScheme)
    }
}

/// Slim plan usage meters: per plan, a name and one refined bar per limit window with
/// under/over even-pace markers. Pace, budget, forecast and reset details live in each
/// row's tooltip; refresh, profile and provider choices in the header and context menu.
struct PCodeUsagePopoverView: View {
    @ObservedObject var usageStore: PCodeUsageStore
    /// Redraw the close hint when the user rebinds its shortcut.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pcodeCardStyle) private var cardStyle
    @Environment(\.pcodeWindowOnScreen) private var windowOnScreen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let activeModel: String
    let directory: String
    let placement: PCodeUsagePanelLayout.Placement
    let surfaceColor: Color
    let dismiss: () -> Void

    private var scale: CGFloat { placement.scale }
    private var isDark: Bool { colorScheme == .dark }
    private var accentColor: Color { cardStyle?.palette.accent.color ?? Color.accentColor }

    @State private var clock = Date()
    @State private var isHovered = false
    @State private var hoveredRowID: String?
    @State private var refreshHovered = false
    @State private var closeHovered = false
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
            if bucket.usageByProvider[provider] != nil { return true }
            // Checked before loading, so a signed-out plan doesn't flash on every retry.
            if let error = error(provider) { return !PCodeUsageStore.isLoggedOutError(error) }
            return loading.contains(provider)
        }
    }

    private struct Plan: Identifiable {
        let id: String
        let provider: String
        let title: String
        let windows: [PCodeUsageWindow]
        let isActive: Bool
        let isStale: Bool
        let isLoading: Bool
        let error: String?
        let email: String?
        let isPlaceholder: Bool
    }

    /// Flat list of rendered plans across visible providers, so dividers and spacing stay
    /// consistent even when Antigravity splits into multiple quota groups.
    private var visiblePlans: [Plan] {
        providers.flatMap { provider -> [Plan] in
            let stale = usageStore.isStale(provider: provider, profileID: profile.id, now: clock)
            let isLoading = loading.contains(provider)
            let providerError = error(provider)
            if let usage = bucket.usageByProvider[provider] {
                let providerActive = followsSession && provider == PCodeUsageStore.provider(forModel: activeModel)
                let name = PCodeUsageStore.shortName(for: provider)
                let email = bucket.emailByProvider[provider] ?? usage.displayEmail
                if provider == "antigravity", let groups = usage.groups, !groups.isEmpty {
                    let activeGroup = providerActive ? usage.group(forModel: activeModel)?.id : nil
                    let shown = groups.filter { showAntigravityClaudeGPT || !$0.isClaudeOrGPT || $0.id == activeGroup }
                    return shown.map { group in
                        let family = group.name.replacingOccurrences(
                            of: #"\s+models?$"#, with: "", options: [.regularExpression, .caseInsensitive])
                        return Plan(
                            id: "\(provider)/\(group.id)",
                            provider: provider,
                            title: "\(name) \(family)",
                            windows: group.windows,
                            isActive: group.id == activeGroup,
                            isStale: stale,
                            isLoading: isLoading,
                            error: providerError,
                            email: email,
                            isPlaceholder: false)
                    }
                }
                return [Plan(
                    id: provider,
                    provider: provider,
                    title: name,
                    windows: usage.windows,
                    isActive: providerActive,
                    isStale: stale,
                    isLoading: isLoading,
                    error: providerError,
                    email: email,
                    isPlaceholder: false)]
            }
            return [Plan(
                id: provider,
                provider: provider,
                title: PCodeUsageStore.shortName(for: provider),
                windows: [],
                isActive: false,
                isStale: false,
                isLoading: isLoading,
                error: providerError,
                email: nil,
                isPlaceholder: true)]
        }
    }

    var body: some View {
        let plans = visiblePlans
        let showsProfile = profile.id != PCodeProfile.defaultID || pinnedProfile != nil
        let bodyMaxHeight = max(
            PCodeUsagePanelLayout.minBodyHeight,
            placement.maxBodyHeight - (showsProfile ? 18 : 0))
        VStack(alignment: .leading, spacing: 0) {
            header
            if showsProfile {
                profileRow
            }
            PCodeCardDivider()
                .opacity(0.75)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if plans.isEmpty {
                        if usageStore.popoverProviders.isEmpty {
                            caption("All plans hidden")
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .help("Right-click to show providers again.")
                        } else {
                            caption("No plan usage")
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .help("No shown provider is signed in. Log in with /login, or right-click to show hidden providers.")
                        }
                    } else {
                        ForEach(Array(plans.enumerated()), id: \.element.id) { index, plan in
                            if index > 0 && !plan.isActive && !plans[index - 1].isActive {
                                PCodeCardDivider()
                                    .opacity(0.6)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                            } else if index > 0 {
                                Spacer().frame(height: 6)
                            }
                            planSection(plan)
                        }
                    }
                }
                .padding(.vertical, 8)
                .frame(width: placement.width, alignment: .leading)
            }
            .scrollIndicators(.never)
            .frame(maxHeight: bodyMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: placement.width, alignment: .leading)
        .onHover { hovering in
            isHovered = hovering
            if !hovering {
                hoveredRowID = nil
                refreshHovered = false
                closeHovered = false
            }
        }
        .onChange(of: loading.isEmpty) { _, isEmpty in
            if !isEmpty { refreshHovered = false }
        }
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

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "gauge.medium")
                .font(.system(size: 9.5 * scale, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Text("USAGE")
                .font(.system(size: 9.5 * scale, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Plan Usage")
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            let isLoading = !loading.isEmpty
            Button {
                refreshHovered = false
                refresh(force: true)
            } label: {
                ZStack {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(refreshHovered ? .primary : .secondary)
                        .opacity(isLoading ? 0 : 1)
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.55)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: 17, height: 17)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(!isLoading && refreshHovered ? (isDark ? 0.14 : 0.10) : 0)))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .onHover { refreshHovered = $0 }
            .opacity(isLoading || isHovered ? 1 : 0.35)
            .help(isLoading ? "Updating usage…" : refreshHelp)
            .accessibilityLabel(isLoading ? "Updating usage" : "Refresh Plan Usage")

            headerIconButton(
                symbol: "xmark",
                hovered: $closeHovered,
                help: PCodeShortcutAction.usage.help("Close"),
                accessibilityLabel: "Close Plan Usage",
                action: dismiss)
            .opacity(isHovered ? 1 : 0.35)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
    }

    private var profileRow: some View {
        HStack(spacing: 4) {
            Image(systemName: pinnedProfile == nil ? "person.crop.circle" : "pin.fill")
                .font(.system(size: 8.5 * scale, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(profile.name)
                .font(.system(size: 9.5 * scale, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .help(pinnedProfile == nil ? "Usage for \(profile.name)" : "Pinned to \(profile.name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pinnedProfile == nil ? "Profile \(profile.name)" : "Pinned profile \(profile.name)")
    }

    private var refreshHelp: String {
        if let updated = PCodeUsageStyle.relativeUpdatedText(
            from: bucket.lastUpdatedByProvider.values.max(), now: clock) {
            return "Refresh (\(updated))"
        }
        return "Refresh usage"
    }

    private func headerIconButton(
        symbol: String,
        hovered: Binding<Bool>,
        help: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(hovered.wrappedValue ? .primary : .secondary)
                .frame(width: 17, height: 17)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(hovered.wrappedValue ? (isDark ? 0.14 : 0.10) : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.wrappedValue = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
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
            .font(.system(size: 10 * scale))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(text)
    }

    private func planSection(_ plan: Plan) -> some View {
        let content = VStack(alignment: .leading, spacing: 5) {
            planHeader(plan)
            if plan.isPlaceholder {
                caption(plan.error ?? (plan.isLoading ? "Checking usage…" : "No usage data yet"))
            } else if plan.windows.isEmpty {
                caption("No limits reported")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.windows) { window in
                        meterRow(window, plan: plan)
                    }
                }
            }
        }

        return Group {
            if plan.isActive {
                content
                    .padding(.horizontal, 6)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(accentColor.opacity(isDark ? 0.095 : 0.065))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(accentColor.opacity(isDark ? 0.20 : 0.16), lineWidth: 0.75)))
                    .padding(.horizontal, 6)
            } else {
                content
                    .padding(.horizontal, 12)
                    .padding(.vertical, 1)
            }
        }
    }

    private func planHeader(_ plan: Plan) -> some View {
        HStack(spacing: 5) {
            if plan.isActive {
                Circle()
                    .fill(accentColor)
                    .frame(width: 5.5, height: 5.5)
                    .shadow(color: accentColor.opacity(isDark ? 0.55 : 0.35), radius: 2.5, x: 0, y: 0)
                    .accessibilityLabel("Active")
            }
            Text(plan.title)
                .font(.system(size: 11 * scale, weight: .semibold))
                .foregroundStyle(plan.isActive ? Color.primary.opacity(0.96) : Color.primary.opacity(0.76))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if let error = plan.error, !plan.isPlaceholder {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 8.5 * scale))
                    .foregroundStyle(.secondary)
                    .help("Refresh failed: \(error)")
                    .accessibilityLabel("Refresh failed: \(error)")
            }
        }
        .help(plan.email ?? plan.title)
    }

    private func meterRow(_ window: PCodeUsageWindow, plan: Plan) -> some View {
        let rowID = "\(plan.id):\(window.id)"
        let rowHovered = hoveredRowID == rowID
        let warning = PCodeUsageStyle.warningInk(for: window, now: clock, scheme: colorScheme)
        let tooltip = window.meterTooltip(now: clock, stale: plan.isStale)
        let label = Text(window.meterLabel)
            .font(.system(size: 10 * scale, weight: .medium))
            .foregroundStyle(.secondary)
        let value = Text(window.titleBarValue(verbose: false))
            .font(.system(size: 10 * scale, weight: .semibold).monospacedDigit())
            .foregroundStyle(warning ?? Color.primary.opacity(plan.isActive ? 0.94 : 0.86))
        let timeLeft = window.meterTimeLeft(now: clock)
        let haloColor: Color = {
            guard let palette = cardStyle?.palette else { return surfaceColor }
            let base = plan.isActive
                ? palette.fill(.docked).mixed(with: palette.accent, isDark ? 0.095 : 0.065)
                : palette.fill(.docked)
            return (rowHovered ? base.mixed(with: palette.foreground, isDark ? 0.055 : 0.045) : base).color
        }()

        return VStack(alignment: .leading, spacing: 2.5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    HStack(spacing: 3.5) {
                        label
                        if let timeLeft {
                            Text("·")
                                .font(.system(size: 9.5 * scale))
                                .foregroundStyle(.quaternary)
                            Text(timeLeft)
                                .font(.system(size: 9.5 * scale, weight: .regular).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Spacer(minLength: 6)
                    value
                }
                HStack(spacing: 0) {
                    label
                    Spacer(minLength: 4)
                    value
                }
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    value
                }
            }
            .lineLimit(1)

            UsageTrack(
                window: window,
                now: clock,
                isActivePlan: plan.isActive,
                trackHeight: 4.5 * scale,
                haloColor: haloColor)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(rowHovered ? (isDark ? 0.055 : 0.045) : 0)))
        .padding(.horizontal, -4)
        .opacity(plan.isStale ? 0.65 : 1)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredRowID = rowID
            } else if hoveredRowID == rowID {
                hoveredRowID = nil
            }
        }
        .help(tooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.popoverLabel)
        .accessibilityValue(tooltip)
    }
}
