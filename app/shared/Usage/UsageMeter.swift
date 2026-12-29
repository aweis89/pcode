import SwiftUI

/// Color helper shared by the Mac's titlebar usage toggle and the usage meters of both apps.
enum UsageStyle {
    /// Warning level for a window: by pace against its reset when that is known (80% used
    /// with a day left is fine, 50% on day one is not), else by how full it is.
    static func pace(for window: UsageWindow, now: Date) -> UsagePace {
        if let pace = window.pace(now: now) { return pace }
        // Past its reset, the percent is the old window's; the new one starts empty.
        if window.hasReset(now: now) { return .onTrack }
        if window.usedPercent >= 90 { return .wellOver }
        if window.usedPercent >= 75 { return .over }
        return .onTrack
    }

    // Refined warning inks that stay crisp on both light and dark card surfaces.
    static func warningInk(for window: UsageWindow, now: Date, scheme: ColorScheme) -> Color? {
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

    static func warningFillGradient(for pace: UsagePace, scheme: ColorScheme) -> LinearGradient {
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

/// The panel uses the full allowance as the scale, never the current pace.
struct UsageMeter {
    let used: Double
    let tick: Double?
    let pace: UsagePace
    let warningStart: Double
    let warningColor: Color

    init(_ window: UsageWindow, now: Date) {
        used = window.fillRatio
        tick = window.evenPacePercent(now: now).map { $0 / 100 }
        let pace = UsageStyle.pace(for: window, now: now)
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

/// One limit as a bar, with a mark where even spending would be by now.
struct UsageTrack: View {
    let window: UsageWindow
    let now: Date
    let accentColor: Color
    let isActivePlan: Bool
    let trackHeight: CGFloat
    let haloColor: Color

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let meter = UsageMeter(window, now: now)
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
                        .fill(UsageStyle.warningFillGradient(for: meter.pace, scheme: colorScheme))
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
