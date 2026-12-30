import SwiftUI

/// A card above the composer for a startup state, with optional buttons.
struct ComposerNotice: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let detail: String
    let isError: Bool
    let actions: [(String, () -> Void)]

    private var tint: Color { isError ? .pcodeError : .pcodeAttention }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
                .padding(.top, 5.5)
                .accessibilityHidden(true)
            AdaptiveActionRowLayout(horizontalSpacing: 12, verticalSpacing: 8, minLeadingWidth: 160) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(surfaceColors.foreground.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(detail)
                        .font(.system(size: 12))
                        .lineSpacing(1.5)
                        .foregroundStyle(surfaceColors.foreground.opacity(0.68))
                        .lineLimit(8)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !actions.isEmpty {
                    ChipFlowLayout(spacing: 6) {
                        ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                            NoticeActionButton(title: action.0, action: action.1)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(
            cardShape
                .fill(surfaceColors.background)
                .overlay(cardShape.fill(tint.opacity(colorScheme == .dark ? 0.08 : 0.045)))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.26 : 0.07), radius: 12, x: 0, y: 3))
        .overlay(
            cardShape
                .strokeBorder(tint.opacity(colorScheme == .dark ? 0.28 : 0.20), lineWidth: 1))
    }
}

/// Clean rounded action button shared by inline composer notices, handover banners, and
/// approval cards, matching the question card's 8pt geometry and staying crisp even in
/// inactive windows.
struct NoticeActionButton: View {
    let title: String
    var prominent = false
    var tint: Color = .accentColor
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 12, weight: prominent ? .semibold : .medium))
                .foregroundStyle(prominent ? Color.pcodeOnAccent : Color.primary)
        }
        .buttonStyle(NoticeActionButtonStyle(
            prominent: prominent,
            tint: tint,
            hovering: hovering && isEnabled,
            isDark: colorScheme == .dark
        ))
        .fixedSize()
        .onHover { hovering = $0 }
    }
}

private struct NoticeActionButtonStyle: ButtonStyle {
    let prominent: Bool
    let tint: Color
    let hovering: Bool
    let isDark: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 8, style: .continuous) }

    func makeBody(configuration: Configuration) -> some View {
        let active = hovering || configuration.isPressed
        configuration.label
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background {
                if prominent {
                    shape.fill(tint)
                        .overlay(shape.fill((isDark ? Color.white : Color.black).opacity(active ? 0.10 : 0)))
                } else {
                    shape.fill(Color.primary.opacity(active ? (isDark ? 0.11 : 0.08) : (isDark ? 0.06 : 0.04)))
                }
            }
            .overlay(
                shape.strokeBorder(
                    prominent ? Color.clear : Color.primary.opacity(isDark ? 0.14 : 0.12),
                    lineWidth: 1
                )
            )
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(shape)
    }
}
