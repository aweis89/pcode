import AppKit
import Combine
import SwiftUI

/// Which control the user clicked on a closed/dormant session's Peek composer tray,
/// so waking the session immediately focuses or opens that exact control.
enum PeekWakeAction: Equatable {
    case focusEditor
    case openModelPicker
    case openSandboxPopover
    case openMCPPopover
    case cycleSendMode
}

/// Disk-seeded composer tray rendered at the bottom of a closed/dormant session's Peek card.
/// Matches `NativeSessionPaneContent`'s layout and pills without spawning a `pcode` host;
/// clicking the editor or any toolbar pill wakes the session in place and forwards the action.
struct ClosedSessionComposerTray: View {
    @Environment(\.pcodePalette) private var pcodePalette
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let seed: SessionSeed
    var sessionID: String? = nil
    /// The session's name, shown on the strip's left as the open editor does when idle.
    let plan: [PlanItem]
    let thinking: ThinkingDisplay
    let thinkingBeforeShown: ThinkingDisplay
    let onToggleThinking: () -> Void
    let onWake: (PeekWakeAction) -> Void
    @ObservedObject private var typography = Typography.shared
    @ObservedObject private var routing = ImplementationRouting.shared
    @State private var agentsPolicy = SessionAgentPolicySnapshot.default

    @AppStorage(ComposerStyle.key) private var style = ComposerStyle.classic
    /// Width of the plan, MCP and Thinking pills, which the session's controls make room for.
    @State private var statusWidth: CGFloat = 0
    @State private var trayWidth: CGFloat = 0

    private var theme: TranscriptTheme {
        TranscriptTheme.make(
            background: NSColor(surfaceColors.background),
            foreground: NSColor(surfaceColors.foreground),
            palette: pcodePalette)
    }

    private var colorScheme: ColorScheme {
        theme.isDark ? .dark : .light
    }

    /// What the live toolbar would show for this seed, so the tray picks the tier the
    /// session will wake into. No Agents pill: a closed session has no running agents.
    static func toolbarContent(
        seed: SessionSeed, modelDisplay: ComposerModelPillDisplay?, effortLabel: String?
    ) -> ComposerToolbarLayout.Content {
        let activeModel = seed.servedModel.isEmpty ? seed.model : seed.servedModel
        return ComposerToolbarLayout.Content(
            model: modelDisplay,
            logoModel: SessionMetadataDisplay.splitModel(activeModel).name,
            isFallback: !seed.rateLimitFallbackFrom.isEmpty || !seed.servedModel.isEmpty,
            effort: effortLabel,
            context: seed.context.isEmpty ? "" : NativeSessionPaneContent.contextLabel(seed.context),
            access: seed.sandbox.enabled ? "Sandbox" : "Full access",
            sendMode: seed.sendMode)
    }

    var body: some View {
        let worker = SessionAgents.pillWorker(
            policy: agentsPolicy, lead: seed.model, team: seed.team,
            spillRoute: SessionAgents.spillRoute(
                lead: seed.model, profileID: nil, routing: routing))
        let modelDisplay = NativeSessionPaneContent.modelPillDisplay(
            model: seed.model, team: seed.team, worker: worker, servedModel: seed.servedModel,
            auto: seed.auto)
        let effortLabel = SessionMetadataDisplay.normalizedEffort(seed.effort)
        let scale = ComposerToolbarLayout.controlScale(typographySize: typography.snapshot.size)
        let content = Self.toolbarContent(seed: seed, modelDisplay: modelDisplay, effortLabel: effortLabel)
        let accessLabel = seed.sandbox.enabled ? "Sandbox" : "Full access"

        let placement = ComposerPlacement(
            style: style, scale: scale,
            buttonsFit: style.buttonsInToolbar(
                cardWidth: trayWidth - 2 * NativeSessionPaneContent.horizontalPadding))

        ComposerFrame(
            placement: placement,
            surface: ComposerSurface(
                style: style, theme: theme, background: theme.background, focused: false)
        ) {
            // Measure the proposal, not a row whose fixed-size pills can be wider than the card.
            GeometryReader { proxy in
                let layout = ComposerToolbarLayout.make(
                    width: proxy.size.width - statusWidth, content: content, scale: scale)
                toolbar(layout: layout, modelDisplay: modelDisplay, worker: worker, effortLabel: effortLabel,
                        accessLabel: accessLabel, scale: scale)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .frame(height: ComposerStatus.stripHeight)
        } leading: {
            attachButton
        } trailing: {
            ComposerSendGlyph(filled: false, scale: scale)
        } editor: {
            ComposerEditorRow(
                placement: placement, height: .measured(0), onTap: { onWake(.focusEditor) }
            ) {
                attachButton
            } trailing: {
                ComposerSendGlyph(filled: false, scale: scale)
            } editor: {
                ComposerStaticText(placeholder: ComposerEditorView.placeholder, style: style)
                    .help(ComposerEditorView.newlineHint)
            }
        }
        .padding(.horizontal, NativeSessionPaneContent.horizontalPadding)
        .frame(maxWidth: NativeSessionPaneContent.cardWidth(for: typography.snapshot)
            + 2 * NativeSessionPaneContent.horizontalPadding)
        .padding(.top, 6)
        .padding(.bottom, style.trayBottomPadding)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trayWidth = $0 }
        .background(surfaceColors.background)
        .environment(\.colorScheme, colorScheme)
        .onAppear { refreshAgentsPolicy() }
        .onChange(of: sessionID) { _, _ in refreshAgentsPolicy() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshAgentsPolicy()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: AgentSettings.didChange)
                .receive(on: RunLoop.main)
        ) { notification in
            let dir = SavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: sessionID)
            if SessionAgents.didChangeAffects(notification: notification, sessionDirectory: dir) {
                refreshAgentsPolicy()
            }
        }
    }

    /// Where the open composer has its attachment menu.
    private var attachButton: some View {
        Button { onWake(.focusEditor) } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary).frame(width: 22, height: 24)
        }
        .buttonStyle(.plain)
        .help("Open the session to attach files")
        .accessibilityLabel("Message options")
    }

    /// The plan, MCP servers and Thinking toggle, as in `NativeActivityStrip`.
    private var statusPills: some View {
        HStack(spacing: 6) {
            if !plan.isEmpty {
                TaskStripSummary(items: plan)
                    .allowsHitTesting(false)
            }
            if let mcp = seed.mcp, mcp.shouldShowIndicator {
                MCPStripPill(
                    mcp: mcp, interactive: true,
                    popoverShown: Binding(get: { false }, set: { _ in onWake(.openMCPPopover) }),
                    session: nil, colorScheme: colorScheme)
            }
            ThinkingToggle(display: thinking, before: thinkingBeforeShown, action: onToggleThinking)
        }
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { statusWidth = $0 }
    }

    private func toolbar(
        layout: ComposerToolbarLayout, modelDisplay: ComposerModelPillDisplay?,
        worker: EffectiveWorker?, effortLabel: String?, accessLabel: String, scale: CGFloat
    ) -> some View {
        HStack(spacing: ComposerToolbarLayout.spacing) {
            if let modelDisplay {
                let isFallback = !seed.rateLimitFallbackFrom.isEmpty || !seed.servedModel.isEmpty
                let team = seed.team
                let effort = layout.effortLabel(effortLabel)
                let activeModel = seed.servedModel.isEmpty ? seed.model : seed.servedModel
                Button { onWake(.openModelPicker) } label: {
                    ComposerModelPillLabel(
                        display: layout.modelDisplay(modelDisplay),
                        isFallback: isFallback,
                        showsChevron: true,
                        isDark: theme.isDark,
                        aboveEditor: true,
                        showsLogo: layout.showsLogo,
                        effort: effort,
                        logoModel: SessionMetadataDisplay.splitModel(activeModel).name
                    )
                    .frame(
                        maxWidth: layout.tier == .compact
                            ? ComposerToolbarLayout.compactModelCap + ComposerModelPillLabel.effortWidth(effort)
                            : nil,
                        alignment: .leading)
                }
                .modifier(ComposerControl())
                .accessibilityLabel(
                    (seed.servedModel.isEmpty ? "" : "\(seed.servedModel), answering instead of ")
                        + (team.map { "\($0.lead) → \($0.worker)" }
                            ?? worker.map { "\(seed.model) → \($0.spec)" } ?? seed.model))
                .accessibilityValue(effortLabel.map { "\(ComposerCompaction.effortName($0)) effort" } ?? "")
                .help(
                    NativeSessionPaneContent.modelPillTooltip(
                        model: seed.model,
                        team: team,
                        rateLimitFallbackFrom: seed.rateLimitFallbackFrom,
                        interactive: true,
                        worker: worker,
                        servedModel: seed.servedModel,
                        auto: seed.auto
                    ) + ComposerModelPillLabel.effortTooltip(effortLabel)
                )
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
                                .font(.system(size: Typography.secondarySize * scale, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(enabled ? tint.opacity(0.92) : .secondary.opacity(0.85))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .contentShape(Capsule())
                }
                .modifier(ComposerControl())
                .layoutPriority(1)
                .help("Access: \(accessLabel)")
                .accessibilityLabel("Access")
                .accessibilityValue(accessLabel)
            }

            if layout.sendModeInline, ComposerToolbarLayout.showsSendModePill(seed.sendMode) {
                Button { onWake(.cycleSendMode) } label: {
                    let isInterrupt = seed.sendMode == "interrupt"
                    let tint: Color = isInterrupt ? .orange : .primary
                    Text(seed.sendMode)
                        .font(.system(size: Typography.secondarySize * scale, weight: seed.sendMode == "steering" ? .regular : .medium))
                        .foregroundStyle(isInterrupt ? tint.opacity(0.92) : .secondary.opacity(0.78))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(tint.opacity(isInterrupt ? 0.09 : 0)))
                        .contentShape(Capsule())
                }
                .modifier(ComposerControl())
                .layoutPriority(1)
                .accessibilityLabel("Send mode")
                .accessibilityValue(seed.sendMode)
            }

            Spacer(minLength: ComposerToolbarLayout.spacerMinLength)

            statusPills.environment(\.pcodeStripDensity, layout.tier == .wide ? .full : .compact)
                .layoutPriority(1)

            if !seed.context.isEmpty, layout.contextInline {
                ContextUsageIndicator(raw: seed.context, scale: scale, dormant: true)
                    .layoutPriority(1)
            }

            if layout.showsOverflow {
                overflowMenu(
                    layout: layout, effortLabel: effortLabel, accessLabel: accessLabel, scale: scale)
                    .layoutPriority(2)
            }
        }
    }

    private func refreshAgentsPolicy() {
        let dir = SavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: sessionID)
        agentsPolicy = SessionAgents.loadPolicy(sessionDirectory: dir)
    }

    /// The controls a tight row can't show inline, as in the live toolbar. Each item wakes
    /// the session with the action its pill would; the live composer then anchors the
    /// effort and access cards on its own overflow button.
    private func overflowMenu(
        layout: ComposerToolbarLayout, effortLabel: String?, accessLabel: String, scale: CGFloat
    ) -> some View {
        // A send mode other than the default hides here only in a tight row: flag it.
        let flagsSendMode = !layout.sendModeInline && seed.sendMode == "interrupt"
        let context = seed.context.isEmpty ? nil : NativeSessionPaneContent.contextLabel(seed.context)
        return Menu {
            if layout.effort == .menu, let effortLabel {
                Button("Thinking Effort: \(effortLabel)…") { onWake(.openModelPicker) }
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
                .frame(width: ComposerToolbarLayout.buttonSide * scale,
                       height: ComposerToolbarLayout.buttonSide * scale)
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
        .modifier(ComposerControl())
        .help("More controls")
        .accessibilityLabel("More composer controls")
        .accessibilityValue(
            NativeSessionPaneContent.overflowAccessibilityValue(
                layout: layout, sendMode: seed.sendMode, context: context,
                effort: effortLabel, access: accessLabel))
    }
}
