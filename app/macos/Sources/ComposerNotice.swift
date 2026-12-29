import SwiftUI

/// A card above the composer for a startup state, with optional buttons.
struct ComposerNotice: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let title: String
    let detail: String
    let isError: Bool
    let actions: [(String, () -> Void)]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(isError ? Color.pcodeError : Color.pcodeAttention)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            AdaptiveActionRowLayout(horizontalSpacing: 10, verticalSpacing: 8, minLeadingWidth: 160) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(surfaceColors.foreground.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(surfaceColors.foreground.opacity(0.65))
                        .lineLimit(8)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !actions.isEmpty {
                    ChipFlowLayout(spacing: 6) {
                        ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                            Button(action.0, action: action.1)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .fixedSize()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(surfaceColors.background)
                .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isError ? Color.red.opacity(0.45) : surfaceColors.divider, lineWidth: 1))
    }
}
