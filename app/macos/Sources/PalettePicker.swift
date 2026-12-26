import SwiftUI

/// Settings › Appearance: every palette as a tiny session in its own colours, on the canvas it
/// would paint right now.
struct PalettePicker: View {
    @ObservedObject var typography: Typography
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 10)], spacing: 12) {
            ForEach(AppPalette.all) { palette in
                PaletteCard(palette: palette, canvas: canvas(palette), isSelected: palette == typography.palette) {
                    typography.palette = palette
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color palette")
    }

    private func canvas(_ palette: AppPalette) -> AppCanvas? {
        guard !typography.usesGhosttyThemes else { return nil }
        let systemTone = colorScheme == .light ? .light : typography.darkCanvas
        return AppCanvas(palette: palette, tone: (typography.canvasMode ?? .dark).tone ?? systemTone)
    }
}

private struct PaletteCard: View {
    let palette: AppPalette
    /// Nil under a Ghostty theme, which every palette then shares.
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
