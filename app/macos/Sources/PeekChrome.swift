import SwiftUI

/// Names the drawer for what it is.
struct PeekBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "eye").font(.system(size: 9.5, weight: .semibold))
            Text("Peek").font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 2)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Peek")
    }
}

/// Compact icon button shared by live and saved session peeks.
struct PeekIconButton<Icon: View>: View {
    let help: String
    let accessibilityLabel: String
    let cardBackground: Color
    var onHover: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button(action: action) {
            icon()
                .foregroundStyle(hovered ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(
                    ZStack {
                        cardBackground
                        Color.primary.opacity(isDark ? 0.14 : 0.10)
                    }
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.primary.opacity(isDark ? 0.24 : 0.18), lineWidth: 1))
                    .opacity(hovered ? 1 : 0)
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover {
            hovered = $0
            onHover($0)
        }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(help)
    }
}
