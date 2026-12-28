import SwiftUI

/// Settings › Appearance › Theme: the colours of light and of dark windows. The ones on screen
/// come first and open; the other side is folded below and says when it applies, so a click on a
/// card in view always changes something.
struct PaletteSettings: View {
    @ObservedObject var typography: Typography
    /// The appearance on screen.
    let current: AppTheme.Appearance

    @Binding var showsOther: Bool

    private var other: AppTheme.Appearance { current.other }

    var body: some View {
        anchored(current) {
            VStack(alignment: .leading, spacing: 6) {
                label(current)
                PalettePicker(typography: typography, appearance: current)
            }
        }
        shade(for: current)
        DisclosureGroup(isExpanded: $showsOther) {
            PalettePicker(typography: typography, appearance: other)
            shade(for: other)
        } label: {
            anchored(other) {
                LabeledContent {
                    Text(typography[keyPath: other.palette].name)
                } label: {
                    label(other)
                }
            }
        }
    }

    @ViewBuilder private func anchored(
        _ side: AppTheme.Appearance, @ViewBuilder content: () -> some View
    ) -> some View {
        switch side {
        case .light: content().settingsAnchor("appearance.lightColors")
        case .dark: content().settingsAnchor("appearance.darkColors")
        }
    }

    private func label(_ side: AppTheme.Appearance) -> some View {
        SettingLabel(
            side == .light ? "Light colors" : "Dark colors",
            detail: typography.usage(of: side, current: current))
    }

    /// The Appearance setting picks the dark canvas itself, except on System.
    @ViewBuilder private func shade(for side: AppTheme.Appearance) -> some View {
        if side == .dark, typography.fixedAppearance == nil, !typography.usesGhosttyThemes {
            Picker("Dark background", selection: $typography.darkCanvas) {
                ForEach(AppCanvas.Tone.allCases.filter { !$0.isLight }, id: \.self) { tone in
                    Text(Typography.CanvasMode(tone).label).tag(tone)
                }
            }
            .pickerStyle(.segmented)
        }
    }
}

extension AppTheme.Appearance {
    var other: Self { self == .light ? .dark : .light }

    /// The settings anchor of this side's colors.
    var colorsAnchor: String { self == .light ? "appearance.lightColors" : "appearance.darkColors" }

    /// Where this side's palette is kept.
    fileprivate var palette: ReferenceWritableKeyPath<Typography, AppPalette> {
        self == .light ? \.lightPalette : \.darkPalette
    }
}

extension Typography {
    /// When the settings for `side` apply, given the appearance on screen.
    func usage(of side: AppTheme.Appearance, current: AppTheme.Appearance) -> String {
        let name = side == .light ? "light" : "dark"
        if side == current { return "In use now" }
        return switch canvasMode {
        case .system: "Used when macOS is in \(name) mode"
        case let mode?: "Not used while Appearance is \(mode.label)"
        // The user's Ghostty config may keep the window in one appearance.
        case nil: "Not in use now: your Ghostty config picks light or dark"
        }
    }
}

/// Every palette as a tiny session in its own colours, on the canvas it paints in `appearance`.
private struct PalettePicker: View {
    @ObservedObject var typography: Typography
    let appearance: AppTheme.Appearance
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 10)], spacing: 12) {
            ForEach(AppPalette.all) { palette in
                PaletteCard(palette: palette, canvas: canvas(palette), isSelected: palette == typography[keyPath: appearance.palette]) {
                    typography[keyPath: appearance.palette] = palette
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appearance == .light ? "Light color palette" : "Dark color palette")
    }

    private func canvas(_ palette: AppPalette) -> AppCanvas? {
        let tone = appearance == .light ? .light : typography.darkCanvas
        guard typography.usesGhosttyThemes else { return AppCanvas(palette: palette, tone: tone) }
        // Only the Ghostty theme on screen has its colours loaded; the other side gets a grey canvas.
        return (colorScheme == .light) == (appearance == .light) ? nil : AppCanvas(palette: .graphite, tone: tone)
    }
}

private struct PaletteCard: View {
    let palette: AppPalette
    /// Nil for the Ghostty theme on screen, which every palette then shares.
    let canvas: AppCanvas?
    let isSelected: Bool
    let select: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: select) {
            VStack(spacing: 6) {
                Group {
                    if let canvas {
                        SettingsPreviewChrome(
                            theme: .make(background: canvas.background.nsColor, foreground: canvas.foreground.nsColor),
                            frame: Color(nsColor: ChromeStyle.frameNSColor(
                                for: canvas.background.nsColor, recessed: canvas.tone.recessesFrame)),
                            content: sample)
                    } else {
                        SettingsPreviewCard(accessibilityLabel: palette.detail, content: sample)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(color(.accent), lineWidth: 2)
                        .padding(.vertical, 2)
                        .opacity(isSelected ? 1 : hovered ? 0.45 : 0))
                HStack(spacing: 4) {
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(color(.accent))
                    }
                    Text(palette.name).fontWeight(isSelected ? .semibold : .regular)
                }
                .font(.callout)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(palette.detail)
        .accessibilityLabel(palette.name)
        .accessibilityHint(palette.detail)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func color(_ role: AppPalette.Role) -> Color { Color(nsColor: palette.color(role)) }

    /// A prompt, a working row, then the marks for needs-you, done, failed and `/btw`.
    private func sample(_ theme: TranscriptTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Fix login test")
                .font(.system(size: 9.5))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    Capsule().fill(Color(nsColor: theme.promptFill(.rightPill, accent: palette.color(.accent)))))
                .frame(maxWidth: .infinity, alignment: .trailing)
            HStack(spacing: 5) {
                Circle()
                    .trim(from: 0.12, to: 0.88)
                    .stroke(
                        AngularGradient(colors: [color(.runningTrail), color(.running)], center: .center),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .frame(width: 9, height: 9)
                Capsule().fill(Color(nsColor: theme.foreground).opacity(0.22)).frame(height: 4)
                Capsule().fill(color(.link)).frame(width: 22, height: 4)
            }
            HStack(spacing: 6) {
                ForEach([AppPalette.Role.attention, .success, .error, .sideThread], id: \.self) { role in
                    Circle().fill(color(role)).frame(width: 7, height: 7)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.pcodeOnAccent)
                    .frame(width: 15, height: 15)
                    .background(Circle().fill(color(.accent)))
            }
        }
    }
}
