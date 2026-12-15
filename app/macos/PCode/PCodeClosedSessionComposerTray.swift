import AppKit
import Combine
import SwiftUI

/// Which control the user clicked on a closed/dormant session's Peek composer tray,
/// so waking the session immediately focuses or opens that exact control.
enum PCodePeekWakeAction: Equatable {
    case focusEditor
    case openModelPicker
    case openEffortPopover
    case openAgentsPopover
    case openSandboxPopover
    case openMCPPopover
    case cycleSendMode
}

/// Disk-seeded composer tray rendered at the bottom of a closed/dormant session's Peek card.
/// Matches `PCodeNativeSessionPaneContent`'s layout and pills without spawning a `pcode` host;
/// clicking the editor or any toolbar pill wakes the session in place and forwards the action.
struct PCodeClosedSessionComposerTray: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let seed: PCodeSessionSeed
    var sessionID: String? = nil
    /// The session's name, shown on the strip's left as the open editor does when idle.
    let title: String
    let plan: [PCodePlanItem]
    let showsThinking: Bool
    let onToggleThinking: () -> Void
    let onWake: (PCodePeekWakeAction) -> Void
    @ObservedObject private var typography = PCodeTypography.shared
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    @State private var agentsPolicy = PCodeSessionAgentPolicySnapshot.default

    private static let cornerRadius: CGFloat = PCodeNativeSessionPaneContent.cornerRadius
    private static let toolbarHeight: CGFloat = 38
    private static let editorHeight: CGFloat = 44

    private var theme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: NSColor(ghostty.config.backgroundColor),
            foreground: NSColor(ghostty.config.foregroundColor))
    }

    private var colorScheme: ColorScheme {
        theme.isDark ? .dark : .light
    }

    private var cardSurfaceColor: Color {
        let base = NSColor(ghostty.config.backgroundColor)
        let lifted = theme.isDark
            ? base.blended(withFraction: 0.065, of: .white)
            : base.blended(withFraction: 0.035, of: theme.foreground)
        return Color(nsColor: lifted ?? theme.promptBackground)
    }

    private var cardBorderColor: Color {
        ghostty.config.foregroundColor.opacity(theme.isDark ? 0.10 : 0.11)
    }

    var body: some View {
        let modelDisplay = PCodeNativeSessionPaneContent.modelPillDisplay(model: seed.model, team: seed.team)
        let effortLabel = PCodeSessionMetadataDisplay.normalizedEffort(seed.effort)
        let contextRatio = PCodeSessionMetadataDisplay.contextFillRatio(seed.context)
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)

        VStack(spacing: 6) {
            // Activity strip matching `PCodeNativeActivityStrip`.
            HStack(spacing: 8) {
                PCodeStripIdleLabel(
                    idle: title.isEmpty ? .empty : .title(outcome: nil, name: title),
                    frozen: true)
                Spacer(minLength: 8)
                if !plan.isEmpty {
                    PCodeTaskStripSummary(items: plan)
                        .allowsHitTesting(false)
                }
                if let mcp = seed.mcp, mcp.shouldShowIndicator {
                    Button { onWake(.openMCPPopover) } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(mcp.enabledCount > 0 ? Color.green.opacity(0.85) : Color.clear)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            mcp.enabledCount > 0 ? Color.clear : Color.secondary.opacity(0.55),
                                            lineWidth: 1))
                                .frame(width: 5.5, height: 5.5)
                            Text(mcp.pillLabel)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(mcp.enabledCount > 0 ? Color.secondary : Color.secondary.opacity(0.82))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(mcp.enabledCount > 0 ? 0.06 : 0.045)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(mcp.tooltipText)
                }
                PCodeThinkingToggle(shown: showsThinking, action: onToggleThinking)
                    .layoutPriority(0.9)
            }
            .frame(height: PCodeDock.statusStripHeight)
            .padding(.horizontal, 6)

            // Composer card matching `PCodeNativeSessionPaneContent.composerCard`.
            VStack(spacing: 0) {
                Text(PCodeComposerEditorView.placeholder)
                    .lineLimit(1)
                    .help(PCodeComposerEditorView.newlineHint)
                    .font(Font(PCodeTypography.shared.snapshot.proseNSFont()))
                    .foregroundStyle(ghostty.config.foregroundColor.opacity(0.38))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, PCodeComposerEditorView.horizontalInset + 5)
                    .padding(.vertical, PCodeComposerEditorView.verticalInset)
                    .frame(height: Self.editorHeight)
                    .contentShape(Rectangle())
                    .onTapGesture { onWake(.focusEditor) }

                HStack(spacing: 6) {
                    if let modelDisplay {
                        let isRateLimitFallback = !seed.rateLimitFallbackFrom.isEmpty
                        let team = seed.team
                        Button { onWake(.openModelPicker) } label: {
                            PCodeComposerModelPillLabel(
                                display: modelDisplay,
                                isRateLimitFallback: isRateLimitFallback,
                                showsChevron: true,
                                isDark: theme.isDark
                            )
                        }
                        .modifier(PCodeComposerControl())
                        .accessibilityLabel(team.map { "\($0.lead) → \($0.worker)" } ?? seed.model)
                        .help(
                            PCodeNativeSessionPaneContent.modelPillTooltip(
                                model: seed.model,
                                team: team,
                                rateLimitFallbackFrom: seed.rateLimitFallbackFrom,
                                interactive: true
                            )
                        )
                    }

                    if let effortLabel {
                        let isExplicit = effortLabel.lowercased() != "default"
                        let pillTint: Color = isExplicit ? Color(nsColor: theme.accent) : .primary
                        Button { onWake(.openEffortPopover) } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "brain")
                                    .font(.system(size: 10, weight: .medium))
                                Text(effortLabel == "persistent" ? "∞" : effortLabel)
                                    .accessibilityLabel(effortLabel)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isExplicit ? pillTint.opacity(0.92) : .secondary.opacity(0.82))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .contentShape(Capsule())
                        }
                        .modifier(PCodeComposerControl())
                        .layoutPriority(1)
                        .help("Thinking effort: \(effortLabel)")
                    }

                    let agentsDisplay = PCodeSessionAgentsPillDisplay.make(
                        policy: agentsPolicy,
                        activeCount: 0,
                        interactive: true
                    )
                    Button { onWake(.openAgentsPopover) } label: {
                        PCodeSessionAgentsPillLabel(
                            display: agentsDisplay,
                            accent: theme.accent,
                            isDark: theme.isDark
                        )
                    }
                    .modifier(PCodeComposerControl())
                    .layoutPriority(1)
                    .help(agentsDisplay.tooltip)
                    .accessibilityLabel(agentsDisplay.accessibilityLabel)

                    Spacer(minLength: 8)

                    if !seed.context.isEmpty {
                        previewContextMeter(text: seed.context, ratio: contextRatio)
                            .layoutPriority(1)
                    }

                    Button { onWake(.openSandboxPopover) } label: {
                        let enabled = seed.sandbox.enabled
                        let tint: Color = enabled ? .green : .primary
                        HStack(spacing: 3.5) {
                            Image(systemName: enabled ? "checkmark.shield" : "shield.slash")
                                .font(.system(size: 10, weight: .semibold))
                            Text(enabled ? "Sandbox" : "Full access")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(enabled ? tint.opacity(0.92) : .secondary.opacity(0.85))
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .contentShape(Capsule())
                    }
                    .modifier(PCodeComposerControl())
                    .layoutPriority(1)

                    Button { onWake(.cycleSendMode) } label: {
                        let isInterrupt = seed.sendMode == "interrupt"
                        let tint: Color = isInterrupt ? .orange : .primary
                        Text(seed.sendMode)
                            .font(.system(size: 10.5, weight: seed.sendMode == "steering" ? .regular : .medium))
                            .foregroundStyle(isInterrupt ? tint.opacity(0.92) : .secondary.opacity(0.78))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(tint.opacity(isInterrupt ? 0.09 : 0)))
                            .contentShape(Capsule())
                    }
                    .modifier(PCodeComposerControl())
                    .layoutPriority(1)

                    Image(systemName: "arrow.up")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.28))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.07)))
                        .layoutPriority(1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .frame(height: Self.toolbarHeight)
            }
            .background(
                shape
                    .fill(cardSurfaceColor)
                    .shadow(
                        color: .black.opacity(theme.isDark ? 0.28 : 0.08),
                        radius: theme.isDark ? 12 : 10,
                        x: 0,
                        y: theme.isDark ? 3 : 2))
            .overlay(
                shape
                    .strokeBorder(cardBorderColor, lineWidth: 1)
                    .allowsHitTesting(false))
            .contentShape(shape)
        }
        .padding(.horizontal, PCodeNativeSessionPaneContent.horizontalPadding)
        .frame(maxWidth: PCodeNativeSessionPaneContent.cardWidth(for: typography.snapshot)
            + 2 * PCodeNativeSessionPaneContent.horizontalPadding)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(ghostty.config.backgroundColor)
        .environment(\.colorScheme, colorScheme)
        .onChange(of: routing.mode) { _, _ in refreshAgentsPolicy() }
        .onAppear { refreshAgentsPolicy() }
        .onChange(of: sessionID) { _, _ in refreshAgentsPolicy() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshAgentsPolicy()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: PCodeAgentSettings.didChange)
                .receive(on: RunLoop.main)
        ) { notification in
            let dir = PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: sessionID)
            if PCodeSessionAgents.didChangeAffects(notification: notification, sessionDirectory: dir) {
                refreshAgentsPolicy()
            }
        }
    }

    private func refreshAgentsPolicy() {
        let dir = PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: sessionID)
        agentsPolicy = PCodeSessionAgents.loadPolicy(sessionDirectory: dir, routingEnabled: routing.mode != "off")
    }

    private func previewContextMeter(text: String, ratio: Double?) -> some View {
        let tint: Color = {
            guard let ratio else { return .secondary }
            if ratio >= 0.90 { return .red.opacity(0.9) }
            if ratio >= 0.75 { return .orange.opacity(0.9) }
            return .secondary
        }()
        let barHeight: CGFloat = 2.5
        return Text(PCodeNativeSessionPaneContent.contextLabel(text))
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(tint.opacity(0.85))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .overlay(alignment: .bottom) {
                if let ratio {
                    GeometryReader { proxy in
                        let fillWidth: CGFloat = ratio > 0 ? max(2, proxy.size.width * ratio) : 0
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.10))
                            if fillWidth > 0 {
                                Capsule(style: .continuous)
                                    .fill(tint.opacity(0.85))
                                    .frame(width: fillWidth)
                            }
                        }
                    }
                    .frame(height: barHeight)
                    .offset(y: barHeight + 2)
                }
            }
            .padding(.horizontal, 4)
            .help("Context window usage")
    }
}
