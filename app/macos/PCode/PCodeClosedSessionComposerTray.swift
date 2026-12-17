import AppKit
import Combine
import SwiftUI

/// Which control the user clicked on a closed/dormant session's Peek composer tray,
/// so waking the session immediately focuses or opens that exact control.
enum PCodePeekWakeAction: Equatable {
    case focusEditor
    case openModelPicker
    case openEffortPopover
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
    /// The composer card's measured width; nil until first laid out (the card's cap is
    /// used meanwhile). Width only, so measuring never changes the tray's height.
    @State private var measuredCardWidth: CGFloat?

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

    /// What the live toolbar would show for this seed, so the tray picks the tier the
    /// session will wake into. No Agents pill: a closed session has no running agents.
    static func toolbarContent(
        seed: PCodeSessionSeed, modelDisplay: PCodeComposerModelPillDisplay?, effortLabel: String?
    ) -> PCodeComposerToolbarLayout.Content {
        PCodeComposerToolbarLayout.Content(
            model: modelDisplay,
            isRateLimitFallback: !seed.rateLimitFallbackFrom.isEmpty,
            effort: effortLabel,
            context: seed.context.isEmpty ? "" : PCodeNativeSessionPaneContent.contextLabel(seed.context),
            access: seed.sandbox.enabled ? "Sandbox" : "Full access",
            sendMode: seed.sendMode)
    }

    var body: some View {
        let worker = PCodeSessionAgents.pillWorker(
            policy: agentsPolicy, lead: seed.model, team: seed.team,
            spillRoute: PCodeSessionAgents.spillRoute(
                lead: seed.model, profileID: nil, routing: routing))
        let modelDisplay = PCodeNativeSessionPaneContent.modelPillDisplay(
            model: seed.model, team: seed.team, worker: worker)
        let effortLabel = PCodeSessionMetadataDisplay.normalizedEffort(seed.effort)
        let contextRatio = PCodeSessionMetadataDisplay.contextFillRatio(seed.context)
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let scale = PCodeComposerToolbarLayout.controlScale(typographySize: typography.snapshot.size)
        let layout = PCodeComposerToolbarLayout.make(
            width: measuredCardWidth ?? PCodeNativeSessionPaneContent.cardWidth(for: typography.snapshot),
            content: Self.toolbarContent(seed: seed, modelDisplay: modelDisplay, effortLabel: effortLabel),
            scale: scale)
        let accessLabel = seed.sandbox.enabled ? "Sandbox" : "Full access"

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

                HStack(spacing: PCodeComposerToolbarLayout.spacing) {
                    if let modelDisplay {
                        let isRateLimitFallback = !seed.rateLimitFallbackFrom.isEmpty
                        let team = seed.team
                        Button { onWake(.openModelPicker) } label: {
                            PCodeComposerModelPillLabel(
                                display: layout.modelDisplay(modelDisplay),
                                isRateLimitFallback: isRateLimitFallback,
                                showsChevron: true,
                                isDark: theme.isDark
                            )
                            .frame(
                                maxWidth: layout.tier == .compact ? PCodeComposerToolbarLayout.compactModelCap : nil,
                                alignment: .leading)
                        }
                        .modifier(PCodeComposerControl())
                        .accessibilityLabel(
                            team.map { "\($0.lead) → \($0.worker)" }
                                ?? worker.map { "\(seed.model) → \($0.spec)" } ?? seed.model)
                        .help(
                            PCodeNativeSessionPaneContent.modelPillTooltip(
                                model: seed.model,
                                team: team,
                                rateLimitFallbackFrom: seed.rateLimitFallbackFrom,
                                interactive: true,
                                worker: worker
                            )
                        )
                    }

                    if let effortLabel, layout.effort != .menu {
                        let isExplicit = effortLabel.lowercased() != "default"
                        let pillTint: Color = isExplicit ? Color(nsColor: theme.accent) : .primary
                        Button { onWake(.openEffortPopover) } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "brain")
                                    .font(.system(size: 10 * scale, weight: .medium))
                                if layout.effort == .full {
                                    Text(effortLabel == "persistent" ? "∞" : effortLabel)
                                        .font(.system(size: 10.5 * scale, weight: .medium))
                                        .lineLimit(1)
                                }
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
                        .accessibilityLabel("Thinking effort")
                        .accessibilityValue(effortLabel)
                    }

                    Spacer(minLength: PCodeComposerToolbarLayout.spacerMinLength)

                    if !seed.context.isEmpty, layout.contextInline {
                        previewContextMeter(text: seed.context, ratio: contextRatio, scale: scale)
                            .layoutPriority(1)
                    }

                    if layout.access != .menu {
                        Button { onWake(.openSandboxPopover) } label: {
                            let enabled = seed.sandbox.enabled
                            let tint: Color = enabled ? .green : .primary
                            HStack(spacing: 3.5) {
                                Image(systemName: enabled ? "checkmark.shield" : "shield.slash")
                                    .font(.system(size: 10 * scale, weight: .semibold))
                                if layout.access == .full {
                                    Text(accessLabel)
                                        .font(.system(size: 10.5 * scale, weight: .medium))
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(enabled ? tint.opacity(0.92) : .secondary.opacity(0.85))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .contentShape(Capsule())
                        }
                        .modifier(PCodeComposerControl())
                        .layoutPriority(1)
                        .help("Access: \(accessLabel)")
                        .accessibilityLabel("Access")
                        .accessibilityValue(accessLabel)
                    }

                    if layout.sendModeInline {
                        Button { onWake(.cycleSendMode) } label: {
                            let isInterrupt = seed.sendMode == "interrupt"
                            let tint: Color = isInterrupt ? .orange : .primary
                            Text(seed.sendMode)
                                .font(.system(size: 10.5 * scale, weight: seed.sendMode == "steering" ? .regular : .medium))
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
                        .accessibilityLabel("Send mode")
                        .accessibilityValue(seed.sendMode)
                    }

                    if layout.showsOverflow {
                        overflowMenu(
                            layout: layout, effortLabel: effortLabel, accessLabel: accessLabel, scale: scale)
                            .layoutPriority(2)
                    }

                    Image(systemName: "arrow.up")
                        .font(.system(size: 11.5 * scale, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.28))
                        .frame(width: PCodeComposerToolbarLayout.buttonSide * scale,
                               height: PCodeComposerToolbarLayout.buttonSide * scale)
                        .background(Circle().fill(Color.primary.opacity(0.07)))
                        .fixedSize()
                        .layoutPriority(3)
                }
                .padding(.horizontal, PCodeComposerToolbarLayout.horizontalPadding)
                .padding(.bottom, 8)
                // Same height as the live toolbar at this scale, so waking doesn't resize the card.
                .frame(height: Self.toolbarHeight + (scale - 1) * 24)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measuredCardWidth = $0 }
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
        agentsPolicy = PCodeSessionAgents.loadPolicy(sessionDirectory: dir)
    }

    /// The controls a tight row can't show inline, as in the live toolbar. Each item wakes
    /// the session with the action its pill would; the live composer then anchors the
    /// effort and access cards on its own overflow button.
    private func overflowMenu(
        layout: PCodeComposerToolbarLayout, effortLabel: String?, accessLabel: String, scale: CGFloat
    ) -> some View {
        // A send mode other than the default hides here only in a tight row: flag it.
        let flagsSendMode = !layout.sendModeInline && seed.sendMode == "interrupt"
        let context = seed.context.isEmpty ? nil : PCodeNativeSessionPaneContent.contextLabel(seed.context)
        return Menu {
            if layout.effort == .menu, let effortLabel {
                Button("Thinking Effort: \(effortLabel)…") { onWake(.openEffortPopover) }
            }
            if layout.access == .menu {
                Button(seed.sandbox.enabled ? "Access: Sandbox…" : "Access: Full Access…") {
                    onWake(.openSandboxPopover)
                }
            }
            if !layout.sendModeInline {
                Button("Send Mode: \(seed.sendMode) (Ctrl+S)") { onWake(.cycleSendMode) }
            }
            if let context, !layout.contextInline {
                Divider()
                Text("Context: \(context)")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11 * scale, weight: .semibold))
                .foregroundStyle(flagsSendMode ? Color.orange : .secondary)
                .frame(width: PCodeComposerToolbarLayout.buttonSide * scale,
                       height: PCodeComposerToolbarLayout.buttonSide * scale)
                .overlay(alignment: .topTrailing) {
                    if flagsSendMode {
                        Circle().fill(Color.orange).frame(width: 5, height: 5).offset(x: -3, y: 3)
                    }
                }
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .modifier(PCodeComposerControl())
        .help("More controls")
        .accessibilityLabel("More composer controls")
        .accessibilityValue(
            PCodeNativeSessionPaneContent.overflowAccessibilityValue(
                layout: layout, sendMode: seed.sendMode, context: context,
                effort: effortLabel, access: accessLabel))
    }

    private func previewContextMeter(text: String, ratio: Double?, scale: CGFloat) -> some View {
        let tint: Color = {
            guard let ratio else { return .secondary }
            if ratio >= 0.90 { return .red.opacity(0.9) }
            if ratio >= 0.75 { return .orange.opacity(0.9) }
            return .secondary
        }()
        let barHeight: CGFloat = 2.5
        return Text(PCodeNativeSessionPaneContent.contextLabel(text))
            .font(.system(size: 10.5 * scale, weight: .medium).monospacedDigit())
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
            .accessibilityLabel("Context window usage \(PCodeNativeSessionPaneContent.contextLabel(text))")
    }
}
