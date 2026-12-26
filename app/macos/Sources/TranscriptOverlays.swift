import AppKit
import Combine
import Darwin
import Foundation
import GhosttyKit
import SwiftUI

/// Pending steering and queued messages, pinned just above the composer. Each is
/// framed like a sent prompt in the transcript's prompt style (`PromptRowView`), so
/// it reads as the message it will become: it rises from the editor when submitted and
/// lifts upward into scrollback when delivered.
struct PendingPromptsOverlay: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject private var preferences = TranscriptPreferences.shared
    let prompts: [PendingPrompt]
    let theme: TranscriptTheme
    @ObservedObject var typography: Typography
    var onEdit: ((PendingPrompt) -> Void)?

    private static let maxVisibleBubbles = 3

    var body: some View {
        let style = preferences.promptStyle
        let visible = Array(prompts.prefix(Self.maxVisibleBubbles))
        let overflow = max(0, prompts.count - visible.count)
        let alignment: HorizontalAlignment = style == .rightPill ? .trailing : .leading
        let columnWidth = TranscriptDocumentView.readingMeasures(for: typography.snapshot).prose

        let bodyWeight = style.bodyWeight(base: typography.snapshot.weight)

        VStack(alignment: alignment, spacing: style == .band ? 0 : 8) {
            ForEach(visible) { item in
                PendingPromptBubble(
                    prompt: item,
                    style: style,
                    theme: theme,
                    bodyFont: Font(typography.snapshot.proseNSFont(weight: bodyWeight)),
                    columnWidth: columnWidth,
                    onEdit: onEdit.map { edit in { edit(item) } })
                    .transition(Self.transition(for: style))
            }

            if overflow > 0 {
                overflowLabel(count: overflow)
                    .allowsHitTesting(false)
                    .padding(.top, style == .band ? 6 : 0)
                    .padding(.leading, style == .band ? ProseRowView.textInsetX : 0)
                    .modifier(TranscriptColumn(alignment: style == .rightPill ? .trailing : .leading,
                                                    width: columnWidth, enabled: style == .band))
                    .transition(Self.transition(for: style))
            }
        }
        // A band spans the pane like the transcript's; the rest sit in its text column.
        .modifier(TranscriptColumn(alignment: style == .rightPill ? .trailing : .leading,
                                        width: columnWidth, enabled: style != .band))
    }

    private func overflowLabel(count: Int) -> some View {
        Text("+\(count) more waiting")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(surfaceColors.foreground.opacity(0.62))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(surfaceColors.background)
                    .shadow(color: .black.opacity(theme.isDark ? 0.28 : 0.08), radius: 6, x: 0, y: 2)
            )
            .overlay(
                Capsule()
                    .strokeBorder(surfaceColors.foreground.opacity(theme.isDark ? 0.14 : 0.10), lineWidth: 1)
            )
    }

    private static func transition(for style: PromptStyle) -> AnyTransition {
        // Scaling a full-width band reads as a wobble; it only slides and fades.
        guard style != .band else {
            return .asymmetric(
                insertion: .offset(y: 16).combined(with: .opacity),
                removal: .offset(y: -14).combined(with: .opacity))
        }
        let anchorIn: UnitPoint = style == .rightPill ? .bottomTrailing : .bottomLeading
        let anchorOut: UnitPoint = style == .rightPill ? .topTrailing : .topLeading
        return .asymmetric(
            insertion: .offset(y: 16)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.96, anchor: anchorIn)),
            removal: .offset(y: -14)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.97, anchor: anchorOut))
        )
    }
}

/// One pending user message, framed for `style`. Steering ones carry the accent and a
/// subtle live pulse; queued next-turn ones stay neutral. Every frame is opaque, since
/// it floats over scrolling transcript text.
private struct PendingPromptBubble: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.displayScale) private var displayScale
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    let prompt: PendingPrompt
    let style: PromptStyle
    let theme: TranscriptTheme
    let bodyFont: Font
    let columnWidth: CGFloat
    /// The edit button is all of the bubble that takes clicks; the rest go to the transcript.
    let onEdit: (() -> Void)?

    private var isSteering: Bool { prompt.mode == .steering }

    private var accentColor: Color {
        Color(nsColor: theme.accent)
    }

    private var foreground: Color { surfaceColors.foreground }

    private var hairlineHeight: CGFloat {
        1.0 / max(1.0, displayScale)
    }

    /// The tint over the opaque backing; a band's matches the transcript band's wash.
    private var surfaceFill: Color {
        switch (style, isSteering) {
        case (.band, true): return accentColor.opacity(theme.isDark ? 0.10 : 0.07)
        case (.band, false): return foreground.opacity(theme.isDark ? 0.035 : 0.036)
        case (.leftWash, false): return foreground.opacity(theme.isDark ? 0.075 : 0.062)
        case (_, true): return accentColor.opacity(theme.isDark ? 0.16 : 0.11)
        case (_, false): return foreground.opacity(theme.isDark ? 0.085 : 0.055)
        }
    }

    private var borderColor: Color {
        if isSteering {
            return accentColor.opacity(theme.isDark ? 0.42 : 0.34)
        }
        return foreground.opacity(theme.isDark ? 0.16 : 0.12)
    }

    /// The transcript band's hairline, accented while steering.
    private var hairlineColor: Color {
        isSteering
            ? accentColor.opacity(theme.isDark ? 0.36 : 0.28)
            : foreground.opacity(theme.isDark ? 0.09 : 0.08)
    }

    private var shadowColor: Color { .black.opacity(theme.isDark ? 0.28 : 0.08) }

    var body: some View {
        switch style {
        case .band: band
        case .bar: bar
        case .rightPill:
            // Shaped like the transcript's pill it lands as.
            rounded(
                cornerRadius: PromptRowView.pillCornerRadius,
                padX: PromptRowView.pillPadX,
                padY: PromptRowView.pillPadY,
                maxWidth: PromptRowView.maxPillWidth(rowWidth: columnWidth),
                alignment: .trailing)
        case .leftWash: rounded(cornerRadius: 11, padX: 14, padY: 9, maxWidth: 540, alignment: .leading)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            label
            PendingPromptText(text: prompt.text, font: bodyFont, foreground: foreground, accent: accentColor)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var label: some View {
        HStack(spacing: 5) {
            if isSteering {
                PulsingSymbolRepresentable(
                    symbolName: "arrow.turn.up.right",
                    pointSize: 9.5,
                    weight: .semibold,
                    tintColor: theme.accent,
                    minOpacity: 0.45,
                    duration: Motion.scaled(Motion.pulseDuration),
                    environmentOnScreen: onScreen
                )
                .fixedSize()
                Text("Steering")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accentColor)
            } else {
                Image(systemName: "clock")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.56))
                Text("Queued")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.62))
            }
            if let onEdit {
                Button(action: onEdit) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(foreground.opacity(0.62))
                        .frame(width: 24, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TurnActionTooltips.edit)
                .accessibilityLabel("Edit prompt")
            }
        }
    }

    /// Edge to edge with top and bottom hairlines, text in the transcript's column.
    private var band: some View {
        content
            .padding(.vertical, 10)
            // Inset like the transcript's band and prose, so a landing prompt doesn't shift.
            .padding(.horizontal, ProseRowView.textInsetX)
            .modifier(TranscriptColumn(alignment: .leading, width: columnWidth, enabled: true))
            .background(
                ZStack {
                    surfaceColors.background
                    surfaceFill
                }
                .allowsHitTesting(false)
            )
            .overlay(alignment: .top) { hairlineColor.frame(height: hairlineHeight).allowsHitTesting(false) }
            .overlay(alignment: .bottom) { hairlineColor.frame(height: hairlineHeight).allowsHitTesting(false) }
    }

    /// A slim accent rail beside the text, as the transcript's bar style draws it.
    private var bar: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isSteering ? accentColor : foreground.opacity(0.3))
                .frame(width: 3)
                .allowsHitTesting(false)
            content
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 6)
        .padding(.trailing, 14)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(surfaceColors.background)
                .shadow(color: shadowColor, radius: 6, x: 0, y: 2)
                .allowsHitTesting(false)
        )
        .frame(maxWidth: 540, alignment: .leading)
    }

    /// The soft pill and wash: a content-hugging rounded surface.
    private func rounded(
        cornerRadius: CGFloat, padX: CGFloat, padY: CGFloat, maxWidth: CGFloat, alignment: Alignment
    ) -> some View {
        content
            .padding(.horizontal, padX)
            .padding(.vertical, padY)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(surfaceColors.background)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(surfaceFill)
                }
                .shadow(color: shadowColor, radius: 6, x: 0, y: 2)
                .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .frame(maxWidth: maxWidth, alignment: alignment)
    }
}

/// Native status card shown in the transcript pane when a session host failed and, in
/// terminal panes only, while it is starting, relaunching or waiting to reconnect.
struct HostConnectionCard: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let state: LiveTranscriptController.ConnectionState
    var onReopen: (() -> Void)? = nil

    var body: some View {
        switch state {
        case .connected:
            EmptyView()
        case .starting:
            card(
                title: "Starting session host…",
                detail: nil,
                isError: false,
                showsSpinner: true,
                showsReopen: false)
        case .relaunching(let attempt, _):
            card(
                title: "Restarting session host…",
                detail: attempt > 1 ? "Attempt \(attempt)" : nil,
                isError: false,
                showsSpinner: true,
                showsReopen: false)
        case .hostStopped(let message):
            card(
                title: message,
                detail: "Waiting to reconnect…",
                isError: false,
                showsSpinner: true,
                showsReopen: false)
        case .failedToStart(let message):
            card(
                title: "Session host didn't start",
                detail: message,
                isError: true,
                showsSpinner: false,
                showsReopen: true)
        case .error(let message):
            card(
                title: "Session host error",
                detail: message,
                isError: true,
                showsSpinner: false,
                showsReopen: true)
        }
    }

    private func card(
        title: String,
        detail: String?,
        isError: Bool,
        showsSpinner: Bool,
        showsReopen: Bool
    ) -> some View {
        HStack(spacing: 10) {
            if showsSpinner {
                ProgressView()
                    .controlSize(.small)
            } else if isError {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isError ? Color.red : surfaceColors.foreground.opacity(0.88))
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(surfaceColors.foreground.opacity(0.58))
                        .lineLimit(4)
                }
            }
            if showsReopen, let onReopen {
                Button("Reopen", action: onReopen)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(surfaceColors.background)
                .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(
                    isError ? Color.red.opacity(0.45) : surfaceColors.divider,
                    lineWidth: 1)
        )
    }
}

/// Confines content to the transcript's centred prose column (`width`, the reading
/// measure), as `TranscriptDocumentView.columnMetrics` lays out its rows.
private struct TranscriptColumn: ViewModifier {
    let alignment: Alignment
    let width: CGFloat
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .frame(maxWidth: width, alignment: alignment)
                .padding(.horizontal, TranscriptDocumentView.horizontalPadding)
                .frame(maxWidth: .infinity, alignment: .center)
        } else {
            content
        }
    }
}
