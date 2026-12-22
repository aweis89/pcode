import AppKit
import Combine
import SwiftUI

/// Visual mode of the current draft text for subtle composer border and badge cues.
enum PCodeComposerDraftMode: Equatable {
    case normal
    case shell
    /// The first word names a command (or alias) the catalog knows.
    case command
    /// A `/` word still being typed that some command name starts with.
    case partialCommand
    /// A finished `/` word no command answers to (`/wrong`, `/wrong args`).
    case unknownCommand

    var isCommand: Bool { self == .command || self == .partialCommand || self == .unknownCommand }

    static func classify(_ raw: String, catalog: PCodeCommandCatalog) -> Self {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .normal }
        if PCodeComposerSession.isShellCommand(trimmed) { return .shell }
        guard trimmed.hasPrefix("/"), !PCodeComposerSession.isPathPrompt(trimmed, catalog: catalog),
              let first = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init)
        else { return .normal }
        if catalog.recognizes(first) { return .command }
        // Nothing typed after the word yet: it may still grow into a command name.
        let stillTyping = trimmed == first && !(raw.last?.isWhitespace ?? false)
        if stillTyping, catalog.hasCommand(startingWith: first) { return .partialCommand }
        return catalog.knowsSessionCommands ? .unknownCommand : .partialCommand
    }
}

/// A native-composer session pane: the transcript above, and below it an opaque composer
/// tray with an elevated card, integrated toolbar (model, context, files, send mode,
/// send/stop), and a quiet activity row that appears only while work or a plan is active.
struct PCodeNativeSessionPaneContent: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var agentUI: PCodeActiveAgentsUIState
    /// Peek: the reader left the result to read the transcript.
    @State private var peekReadsTranscript = false
    /// Peek: the session has a finished answer to lead with (fed from the tree store).
    @State private var peekHasAnswer = false
    /// False for a non-interactive snapshot; true for both the active pane and interactive Peek.
    var interactive = true
    /// True where the pane has a Session Inspector to jump into (false in Peek).
    var canOpenInspector = true
    /// Fired when the user focuses the composer, opens a popover/picker, or edits inside Peek
    /// so Peek pins itself and won't auto-dismiss on mouse-out.
    var onInteract: (() -> Void)? = nil
    /// Optional background override (e.g. Conductor's lifted side-card surface) so the
    /// transcript, dissolve fade, and composer tray blend seamlessly with the card chrome.
    var surfaceBackground: NSColor? = nil
    /// Set only in the workspace's own detail pane, where the empty-pane block shows.
    @Environment(\.pcodeWorkspace) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pcodeOverviewHidesComposer) private var overviewHidesComposer
    @Environment(\.pcodeWindowOnScreen) private var windowOnScreen
    /// Zero until the editor reports: the style's minimum height stands in.
    @State private var contentHeight: CGFloat = 0
    /// This view's entry in the session's viewers, which decide whether its host streams
    /// every delta or merges them (`PCodeComposerSession.setViewer`).
    @State private var viewerID = UUID()
    @State private var isFocused = false
    @State private var sandboxPopoverShown = false
    @State private var mcpPopoverShown = false
    /// The plan's checklist as a popover on the strip's meter, where the pane has no room
    /// for the card (`session.planCardPinned`).
    @State private var planPopoverShown = false
    /// The plan the inspector shows inline (Activity, or the Files page before the first
    /// edit), mirrored from `pane.inspectorState`; the floating copies defer to it.
    @State private var inspectorInlinePlan: PCodeInlinePlanSurface?
    /// An open `/btw` card hides the inspector, and the inline plan with it.
    @State private var btwHidesInspector = false
    /// Measured height of the upper transcript region so the gutter card never pushes or
    /// overflows a short pane.
    @State private var transcriptHeight: CGFloat = 0
    /// Measured height of the composer card so its completion menu caps to the room above it.
    @State private var composerCardHeight: CGFloat = 0
    /// The card with its controls row, for the styles that put the row under the text.
    @State private var composerStackHeight: CGFloat = 0
    @AppStorage(PCodeComposerStyle.key) private var style = PCodeComposerStyle.classic
    @AppStorage(PCodeModelPlacement.key) private var placement = PCodeModelPlacement.aboveEditor
    /// True while `composerCard` is mounted so deferred composer-anchored popovers wait for their anchor.
    @State private var composerCardMounted = false
    /// The reading column follows the font, and the plan card sits beside that column.
    @ObservedObject private var typography = PCodeTypography.shared
    /// Recording replaces the input visually, without unmounting its text view.
    @ObservedObject private var dictation = PCodeDictation.shared
    @ObservedObject private var speechPrefs = PCodeSpeechPreferences.shared

    /// A `700pt` text column (`14pt` inset each side), centered like the transcript's
    /// prose column, which sits inside it at its narrower reading measure.
    static let maxCardWidth: CGFloat = PCodeTranscriptDocumentView.maxContentWidth + 28

    /// `maxCardWidth`, widened to keep the card as wide as a prose column the user widened
    /// past it (Settings > Prose Width), so replies still sit square under the composer.
    /// Only that setting widens it: a column grown by font size or Mono style keeps the stock card.
    static func cardWidth(for typography: PCodeTypographySnapshot) -> CGFloat {
        guard typography.proseWidth > PCodeTypography.defaultProseWidth else { return maxCardWidth }
        return max(maxCardWidth, PCodeTranscriptDocumentView.readingMeasures(for: typography).prose + 28)
    }
    static let horizontalPadding: CGFloat = 16
    static let cornerRadius: CGFloat = 15
    static let trayBottomPadding: CGFloat = 12
    /// Breathing room kept between the completion menu and the pane's top edge.
    static let completionTopMargin: CGFloat = 8
    static let toolbarHeight: CGFloat = 36
    /// Space under the toolbar's pills, inside the card.
    static let toolbarBottomPadding: CGFloat = 7
    /// Gap between the strip and the card in the tray's `VStack`.
    private static let stripCardSpacing: CGFloat = 6

    /// Animate composer height changes while editing, but snap straight to single-line
    /// height when clearing the draft (e.g. on submit) so the composer never lags behind the reply.
    static func editorHeightAnimation(hasDraft: Bool, reduceMotion: Bool) -> Animation? {
        hasDraft ? PCodeMotion.disclosure(reduceMotion: reduceMotion) : nil
    }

    /// Vertical room above `composerCard` inside a pane `paneHeight` tall, leaving the
    /// popup gap above the card and a small margin below the pane's top edge.
    static func completionMaxHeight(paneHeight: CGFloat, composerCardHeight: CGFloat) -> CGFloat {
        max(
            0,
            floor(paneHeight - trayBottomPadding - composerCardHeight
                - PCodeCompletionLayer.margin - completionTopMargin))
    }

    private var baseBackgroundNSColor: NSColor {
        surfaceBackground ?? NSColor(surfaceColors.background)
    }

    private var baseBackgroundColor: Color {
        Color(nsColor: baseBackgroundNSColor)
    }

    private var theme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: baseBackgroundNSColor,
            foreground: NSColor(surfaceColors.foreground))
    }

    private var colorScheme: ColorScheme {
        theme.isDark ? .dark : .light
    }

    private var cardSurfaceColor: Color {
        let base = baseBackgroundNSColor
        let lifted = theme.isDark
            ? base.blended(withFraction: 0.09, of: .white)
            : base.blended(withFraction: 0.05, of: theme.foreground)
        return Color(nsColor: lifted ?? theme.promptBackground)
    }

    private var hasTitleControls: Bool {
        interactive && onInteract == nil && PCodeWindowTitleBar.hasSessionControls(pane: pane, workspace: workspace)
    }

    private var editorPlaceholder: String {
        if session.isConductor { return PCodeConductor.composerPlaceholder }
        return PCodeComposerCompaction.placeholder(busy: session.isTurnRunning, sendMode: session.nextSendMode)
    }

    private var draftMode: PCodeComposerDraftMode { session.draftMode }

    private var hasDraft: Bool { session.hasDraft }

    @Environment(\.colorSchemeContrast) private var contrast
    /// `.peek` inside a Peek card, which labels its composer's destination.
    @Environment(\.pcodeTranscriptPausePolicy) private var pausePolicy

    private var cardBorderColor: Color {
        switch draftMode {
        case .shell:
            return Color.orange.opacity(theme.isDark ? 0.50 : 0.55)
        case .unknownCommand:
            return Color.red.opacity(theme.isDark ? 0.42 : 0.45)
        case .command:
            return Color(nsColor: theme.accent).opacity(contrast == .increased ? 0.9 : (isFocused ? 0.50 : 0.28))
        case .normal, .partialCommand:
            return surfaceColors.foreground.opacity(contrast == .increased ? 0.5 : style.borderOpacity(focused: isFocused))
        }
    }

    /// Line has no outline to thicken, so its rule takes the accent while it has the keyboard.
    private var ruleTakesAccent: Bool {
        style == .line && isFocused && (draftMode == .normal || draftMode == .partialCommand)
    }

    private var showsActivityStrip: Bool {
        let status = session.composerStatus
        let hasBtw = !session.isConductor
            && (status.btwRunning > 0 || status.btwReady > 0 || session.btwThreadCount > 0
                || session.btwDrawer.isOpen)
        return status.busy
            || status.starting
            || PCodeMCPState.stripShowsIndicator(
                session.mcpState, hasTitleControls: hasTitleControls, isConductor: session.isConductor)
            || planPopoverShown
            || !status.cacheNote.isEmpty
            || status.steeringPending > 0
            || status.queued > 0
            || status.jobs > 0
            || !pane.commandsStore.postTurnFailedJobIDs.isEmpty
            || hasBtw
    }

    /// Style the model families we know (`claude-opus-5-5` → `Opus 5.5`, `gpt-6.3-astra`
    /// → `GPT-6.3 Astra`, `gemini-3.8-flash` → `Gemini 3.8 Flash`) and keep any other ID
    /// intact. The provider is drawn beside it, and the tooltip keeps the raw ID.
    static func modelLabel(_ name: String) -> String {
        if name.hasPrefix("gpt-"), name.dropFirst(4).first?.isNumber == true {
            let parts = name.split(separator: "-", maxSplits: 2)
            guard parts.count == 3, parts[2].allSatisfy(\.isLetter) else { return "GPT-" + name.dropFirst(4) }
            return "GPT-\(parts[1]) \(parts[2].capitalized)"
        }
        if name.hasPrefix("claude-") {
            // `claude-<family>-<major>[-<minor>][-<yyyymmdd>]`; the older
            // `claude-3-5-sonnet` order stays as it is.
            var parts = name.dropFirst(7).split(separator: "-").map(String.init)
            if let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) { parts.removeLast() }
            if parts.count == 2, parts[1] == "latest" { return "\(parts[0].capitalized) (latest)" }
            guard let family = parts.first, family.allSatisfy(\.isLetter),
                  (2...3).contains(parts.count),
                  parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isNumber) })
            else { return name }
            return "\(family.capitalized) \(parts.dropFirst().joined(separator: "."))"
        }
        if name.hasPrefix("gemini-"), name.dropFirst(7).first?.isNumber == true {
            let words = name.split(separator: "-").map { word in
                word.first?.isNumber == true ? String(word) : word.capitalized
            }
            return words.joined(separator: " ")
        }
        return name
    }

    /// `worker` (from `PCodeSessionAgents.pillWorker`) shows `Lead → Worker` in short names.
    static func modelPillDisplay(
        model: String,
        team: PCodeModelTeamInfo?,
        worker: PCodeEffectiveWorker? = nil,
        servedModel: String = ""
    ) -> PCodeComposerModelPillDisplay? {
        // The model answering, when the provider swapped the chosen one for another.
        let model = servedModel.isEmpty ? model : servedModel
        let parts = PCodeSessionMetadataDisplay.splitModel(model)
        guard !parts.name.isEmpty else { return nil }
        if team == nil, let worker {
            // The lead keeps its provider (`claude` and `anthropic` serve the same model);
            // the toolbar's tiers drop it only when tight.
            return PCodeComposerModelPillDisplay(
                provider: parts.provider,
                model: PCodeSessionAgents.shortModelName(model),
                isTeam: false,
                worker: PCodeSessionAgents.shortModelName(worker.spec)
            )
        }
        return PCodeComposerModelPillDisplay(
            provider: parts.provider,
            model: modelLabel(parts.name),
            isTeam: team != nil,
            worker: team?.shortWorker
        )
    }

    static func contextLabel(_ text: String) -> String {
        guard text.hasSuffix("/?") else { return text }
        let used = text.dropLast(2).trimmingCharacters(in: .whitespaces)
        return used.isEmpty ? text : "\(used) tokens"
    }

    /// Just the tokens used, for a narrow row: the bar under them still shows the share.
    static func compactContextLabel(_ text: String) -> String {
        let used = text.prefix { $0 != "/" }.trimmingCharacters(in: .whitespaces)
        return used.isEmpty ? text : used
    }

    /// The context indicator's tooltip, spelling out its token counts.
    static func contextUsageHelp(_ raw: String) -> String {
        let parts = raw.replacingOccurrences(of: "·", with: "")
            .split(separator: "/", maxSplits: 1)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].isEmpty else { return "Context window usage" }
        if parts[1] == "?" { return "Context window: \(parts[0]) tokens used" }
        return "Context window: \(parts[0]) of \(parts[1]) tokens used"
    }

    static func modelPillTooltip(
        model: String,
        team: PCodeModelTeamInfo?,
        rateLimitFallbackFrom: String,
        interactive: Bool,
        worker: PCodeEffectiveWorker? = nil,
        servedModel: String = ""
    ) -> String {
        if !servedModel.isEmpty {
            let base = modelPillTooltip(
                model: model, team: team, rateLimitFallbackFrom: rateLimitFallbackFrom,
                interactive: interactive, worker: worker)
            return "\(servedModel) is answering, not \(model). Your organization may restrict that model, "
                + "or the provider redirected the request.\n\(base)"
        }
        if team == nil, let worker {
            let base = modelPillTooltip(
                model: model, team: nil, rateLimitFallbackFrom: rateLimitFallbackFrom, interactive: interactive)
            return "\(base)\nWorkers: \(worker.spec) — \(PCodeSessionAgents.sourceDescription(worker))"
        }
        let isFallback = !rateLimitFallbackFrom.isEmpty
        if let team {
            if isFallback {
                let base = "Team \(team.spec) (\(team.lead) → \(team.worker)), now \(model), switched from \(rateLimitFallbackFrom) due to rate limit"
                return interactive ? "\(base) — click to change model (\(PCodeShortcutAction.modelHint))" : base
            }
            let base = "Team \(team.spec): \(team.lead) → \(team.worker)"
            return interactive ? "\(base) — click to change model (\(PCodeShortcutAction.modelHint))" : base
        }
        if isFallback {
            let base = "\(model) — switched from \(rateLimitFallbackFrom) due to rate limit"
            return interactive ? "\(base) — click to change model (\(PCodeShortcutAction.modelHint))" : base
        }
        return interactive ? "Switch model (\(PCodeShortcutAction.modelHint)) — \(model)" : model
    }

    private var activeContext: String {
        !session.state.context.isEmpty ? session.state.context : pane.contextUsage
    }

    /// The context meter rides the row above the editor when that row is shown;
    /// otherwise it stays in the card beside the send button.
    private var contextAboveEditor: Bool {
        !overviewHidesComposer && placement.showsAboveEditor(hasTitleControls: hasTitleControls)
    }

    private var draftProject: PCodeDraftProjectControls? {
        guard interactive, pane.isBlank, !session.isConductor, let workspace else { return nil }
        return PCodeDraftProjectControls(workspace: workspace, pane: pane, session: session)
    }

    var body: some View {
        GeometryReader { geometry in
            let maxEditor = max(40, geometry.size.height * 0.36)
            let editorHeight = min(maxEditor, contentHeight)
            let cardWidth = min(max(0, geometry.size.width - 2 * Self.horizontalPadding), Self.cardWidth(for: typography.snapshot))
            // The menu opens above the card: count everything between that and the pane's edge.
            let measuredHeight = style.toolbarBelow ? composerStackHeight : composerCardHeight
            let measuredCardHeight = (measuredHeight > 0 ? measuredHeight : editorHeight)
                + style.trayBottomPadding - Self.trayBottomPadding
            let completionMaxHeight: CGFloat? = geometry.size.height > 0
                ? Self.completionMaxHeight(
                    paneHeight: geometry.size.height,
                    composerCardHeight: measuredCardHeight)
                : nil
            let planCardWidth = PCodePlanCardLayout.cardWidth(
                paneWidth: geometry.size.width, typography: typography.snapshot)
            let inPeek = onInteract != nil
            let showsResult = PCodeSessionResultPlacement.applies(
                interactive: interactive, isConductor: session.isConductor,
                inPeek: inPeek, isBlank: pane.isBlank)
            // Peek leads with the narrow result of a finished session; the transcript stays
            // mounted under it and one click away.
            let peekResult = PCodePeekResultPlacement.applies(
                inPeek: inPeek, interactive: interactive, isConductor: session.isConductor,
                isBlank: pane.isBlank, isRunning: pane.isTurnInFlight,
                hasAnswer: peekHasAnswer,
                readingTranscript: peekReadsTranscript)
            let workerID = showsResult && !peekResult ? agentUI.selectedAgentID : nil
            let showsPlanCard = workerID == nil && interactive && PCodePlanPlacement.showsFloatingCard(
                pinned: session.planCardPinned, cardFits: planCardWidth != nil,
                hasPlan: !session.state.plan.isEmpty, inlineVisible: inlinePlan != nil,
                resultShowsPlan: peekResult || (showsResult && !pane.isTurnInFlight))
            let hideComposer = overviewHidesComposer
            let showStrip = workerID != nil || (!hideComposer && placement.showsAboveEditor(hasTitleControls: hasTitleControls))
                || showsActivityStrip || draftProject != nil || session.isConductor || !hasTitleControls
                || draftMode != .normal || session.composerStatus.sendModeOnce || session.nextSendMode != "steering"
            let noticeVerticalPadding: CGFloat = (hideComposer && !showsActivityStrip) ? 6 : 0
            VStack(spacing: 0) {
                // Upper region: transcript, ending cleanly above the composer tray.
                ZStack(alignment: .bottom) {
                    // One view of a session: the transcript, ending in the session's result
                    // (`PCodeTranscriptResultFooter`). In Peek the result is laid over the
                    // transcript, which stays mounted so its pin, answer hold and scroll
                    // position are exactly as the reader left them.
                    PCodeActiveAgentsPaneLayer(
                        pane: pane,
                        selectedID: workerID,
                        theme: theme
                    ) {
                        VStack(spacing: 0) {
                            if showsResult, let workspace {
                                PCodeSessionAttentionHost(workspace: workspace, pane: pane)
                            }
                            PCodeMainWindowTranscriptView(
                                sessionID: pane.sessionID,
                                hostID: session.hostID,
                                bottomContentInset: 0,
                                nativePane: pane,
                                surfaceBackground: surfaceBackground,
                                showsResultFooter: showsResult)
                        }
                    }
                    .environment(\.pcodeWindowOnScreen, windowOnScreen && !peekResult)
                    .opacity(peekResult ? 0 : 1)
                    .allowsHitTesting(!peekResult)
                    .accessibilityHidden(peekResult)

                    if peekResult, let workspace {
                        PCodePeekResultView(
                            pane: pane, session: session, workspace: workspace, theme: theme
                        ) { peekReadsTranscript = true }
                    }

                    // Soft bottom dissolve so scrolled lines melt into the composer tray.
                    LinearGradient(
                        colors: [
                            baseBackgroundColor.opacity(0),
                            baseBackgroundColor,
                        ],
                        startPoint: .top,
                        endPoint: .bottom)
                        .frame(height: 14)
                        .allowsHitTesting(false)

                    // An empty state, not transcript content: it fades as the pane
                    // stops being blank and never scrolls into history.
                    if interactive, pane.isBlank, let workspace {
                        if session.isConductor {
                            PCodeConductorEmptyView(
                                workspace: workspace, transcript: session.transcript, theme: theme)
                                .transition(.opacity)
                        } else {
                            PCodeEmptyPaneView(
                                workspace: workspace, pane: pane, transcript: session.transcript, theme: theme)
                                .transition(.opacity)
                        }
                    }
                }
                .animation(
                    PCodeMotion.overlay(isOpen: pane.isBlank, reduceMotion: reduceMotion),
                    value: pane.isBlank)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { transcriptHeight = $0 }
                .overlay(alignment: .bottomTrailing) {
                    ZStack(alignment: .bottomTrailing) {
                        if showsPlanCard, let planCardWidth {
                            let maxListHeight = PCodePlanCardLayout.cardListMaxHeight(
                                transcriptHeight: transcriptHeight)
                            if maxListHeight > 0 {
                                planCard(maxListHeight: maxListHeight)
                                    .frame(width: planCardWidth)
                                    .padding(.trailing, PCodePlanCardLayout.trailingMargin)
                                    .padding(.bottom, PCodePlanCardLayout.bottomMargin)
                                    .transition(PCodeMotion.popoverTransition(
                                        anchor: .bottomTrailing, upward: true, reduceMotion: reduceMotion))
                            }
                        }
                    }
                    .animation(
                        PCodeMotion.popover(isOpen: showsPlanCard, reduceMotion: reduceMotion),
                        value: showsPlanCard)
                }
                .zIndex(0)

                // Lower region: opaque composer tray (popovers overflow upward over the transcript).
                VStack(spacing: Self.stripCardSpacing) {
                    cards(verticalPadding: noticeVerticalPadding)
                    let ownsModel = !hideComposer && placement.showsAboveEditor(hasTitleControls: hasTitleControls)
                    // The controls and the text share one surface; otherwise only the text has one.
                    let unified = !hideComposer && style.isUnified(controlsAboveEditor: ownsModel)
                    let toolbarBelow = unified && style.toolbarBelow
                    let buttonsInToolbar = style.buttonsInToolbar(cardWidth: cardWidth)
                    let toolbarButtons = toolbarBelow && buttonsInToolbar && workerID == nil
                    PCodeComposerStack(toolbarBelow: toolbarBelow, spacing: unified ? 0 : Self.stripCardSpacing) {
                        if showStrip || toolbarButtons {
                            HStack(spacing: 4) {
                                if toolbarButtons { leadingControls(inToolbar: true, inlineAgents: !showStrip && showsResult) }
                                if showStrip {
                                    fittedStrip(ownsModel: workerID == nil && ownsModel) { modelControls, showsLatest in
                                        if let workerID {
                                            PCodeWorkerDestination(pane: pane, store: pane.agentsStore, id: workerID)
                                                .pcodeIdealWidth(atMost: 260)
                                                .layoutPriority(1)
                                        } else if !hideComposer {
                                            paneControls(
                                                width: cardWidth, canSwitchAgents: showsResult, modelControls: modelControls)
                                        }
                                        PCodeNativeActivityStrip(
                                            pane: pane,
                                            hasTitleControls: hasTitleControls,
                                            status: session.composerStatus,
                                            tasks: session.isTurnRunning || planPopoverShown ? session.state.plan : [],
                                            mcp: session.mcpState,
                                            mcpPopoverShown: $mcpPopoverShown,
                                            planPopoverShown: $planPopoverShown,
                                            planShown: showsPlanCard || planPopoverShown || inlinePlan != nil,
                                            interactive: interactive,
                                            session: session,
                                            btwDrawer: session.btwDrawer,
                                            commandsStore: pane.commandsStore,
                                            agentsStore: pane.agentsStore,
                                            showsThinking: pane.showsThinking,
                                            showsThinkingToggle: !hasTitleControls && interactive && !peekResult && !session.isConductor,
                                            activeAgentsStripEnabled: showsResult,
                                            viewingWorker: workerID != nil,
                                            colorScheme: colorScheme,
                                            showsCompactStop: session.isTurnRunning && interactive,
                                            onTogglePlan: interactive ? { togglePlan(cardFits: planCardWidth != nil) } : nil,
                                            onOpenWaitingWorker: (interactive && showsResult) ? { agentID in
                                                pane.showActiveAgent(agentID)
                                            } : nil,
                                            onOpenJobsPill: (interactive && canOpenInspector) ? {
                                                workspace?.dismissDockedConductorIfNeeded()
                                                pane.flushDeferredInspectorEvents()
                                                let targetID = pane.commandsStore.postTurnFailedJobIDs.last
                                                    ?? pane.commandsStore.commands.first(where: { $0.isRunning && $0.isBackgroundJob })?.id
                                                pane.commandsStore.clearPostTurnFailedJobs()
                                                pane.inspectorState.openCommand(callID: targetID)
                                            } : nil,
                                            context: contextAboveEditor ? activeContext : "",
                                            controlScale: controlScale,
                                            showsLatest: showsLatest)
                                    }
                                } else {
                                    Spacer(minLength: 0)
                                }
                                if toolbarButtons { trailingControls(inToolbar: true) }
                            }
                            // As tall as the buttons even when a snapshot leaves them out.
                            .frame(minHeight: toolbarButtons ? PCodeComposerToolbarLayout.buttonSide * controlScale : nil)
                            .padding(style.controlsPadding(unified: unified))
                            .padding(.leading, toolbarBelow ? style.buttonInsets.leading : 0)
                            .padding(.trailing, toolbarBelow ? style.buttonInsets.trailing : 0)
                            .overlay(alignment: .bottom) {
                                if unified, !toolbarBelow {
                                    Rectangle().fill(surfaceColors.foreground.opacity(0.09))
                                        .frame(height: 1).padding(.horizontal, 14).allowsHitTesting(false)
                                }
                            }
                            .accessibilityHidden(!showsActivityStrip && !interactive)
                            .zIndex(1)
                            .layoutValue(key: PCodeComposerToolbarKey.self, value: true)
                        }
                        if !hideComposer {
                            Group {
                                if let workerID {
                                    PCodeWorkerComposer(
                                        pane: pane, store: pane.agentsStore, id: workerID, theme: theme,
                                        maxHeight: maxEditor, isFocused: $isFocused, style: style)
                                        .id(workerID)
                                } else {
                                    composerCard(
                                        editorHeight: editorHeight, inlineButtons: !buttonsInToolbar,
                                        inlineAgents: !showStrip && showsResult)
                                }
                            }
                                .background { if !unified { cardSurface } }
                                .onAppear {
                                    composerCardMounted = true
                                    consumePendingPopover()
                                }
                                .onDisappear { composerCardMounted = false }
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerCardHeight = $0 }
                                .overlay(alignment: .topLeading) {
                                    if interactive, workerID == nil {
                                        PCodeComposerCompletionLayer(
                                            completion: session.completion,
                                            maxWidth: cardWidth,
                                            maxHeight: completionMaxHeight,
                                            anchorX: { session.menuAnchorX() },
                                            onAccept: { session.takeRow($0) })
                                    }
                                }
                                .zIndex(2)
                        }
                    }
                    .background { if unified { cardSurface } }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerStackHeight = $0 }
                }
                .frame(width: cardWidth)
                .overlay(alignment: .top) {
                    // The guide sits on the ZStack: SwiftUI drops one on content inside an `if`.
                    ZStack {
                        if let toast = session.toast {
                            toastPill(toast)
                                .fixedSize(horizontal: false, vertical: true)
                                .allowsHitTesting(false)
                                .transition(PCodeMotion.toastTransition(reduceMotion: reduceMotion))
                        } else if interactive, let suggestion = dictation.suggestion(for: session) {
                            // The user just fixed a dictated word: offer to remember it.
                            PCodeDictationSuggestionChip(
                                offer: suggestion.offer, foreground: surfaceColors.foreground,
                                surface: cardSurfaceColor, accent: theme.accent, isDark: theme.isDark)
                                .fixedSize(horizontal: false, vertical: true)
                                .transition(PCodeMotion.toastTransition(reduceMotion: reduceMotion))
                        }
                    }
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                }
                .padding(.top, (!hideComposer || showsActivityStrip) ? 6 : 0)
                .padding(.bottom, hideComposer ? (showsActivityStrip ? 6 : 0) : style.trayBottomPadding)
                .frame(maxWidth: .infinity)
                .background(baseBackgroundColor)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: PCodeInspectorOverlayBottomInsetKey.self,
                            value: proxy.size.height
                        )
                    }
                }
                .zIndex(1)
            }
            .background(baseBackgroundColor)
            .environment(\.colorScheme, colorScheme)
            .animation(Self.editorHeightAnimation(hasDraft: hasDraft, reduceMotion: reduceMotion), value: contentHeight)
            .animation(
                PCodeMotion.toast(isVisible: session.toast != nil, reduceMotion: reduceMotion),
                value: session.toast)
            .animation(
                PCodeMotion.toast(isVisible: dictation.suggestion != nil, reduceMotion: reduceMotion),
                value: dictation.suggestion)
            .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: isFocused)
            .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: draftMode)
            .onReceive(peekHasAnswerUpdates) { peekHasAnswer = $0 }
            .onChange(of: session.mcpState.shouldShowIndicator) { _, visible in
                if !visible { mcpPopoverShown = false }
            }
            .onChange(of: session.state.plan.isEmpty) { _, empty in
                if empty { planPopoverShown = false }
            }
            .onChange(of: planCardWidth != nil) { _, cardFits in
                guard !peekResult else { return }
                PCodePlanCardLayout.reconcileForWidth(
                    pinned: &session.planCardPinned,
                    popoverShown: &planPopoverShown,
                    cardFits: cardFits)
            }
            .onChange(of: session.planToggleToken) { _, _ in
                if interactive { togglePlan(cardFits: planCardWidth != nil) }
            }
            .onReceive(pane.inspectorState.$visibleInlinePlan) { inspectorInlinePlan = $0 }
            .onReceive(session.btwDrawer.$visible.combineLatest(session.btwDrawer.$thread)
                .map { visible, thread in visible && thread != nil }.removeDuplicates()
            ) { open in
                if open != btwHidesInspector { btwHidesInspector = open }
            }
            .onChange(of: inlinePlan != nil) { _, inline in
                // The plan came into view in the inspector: drop the floating copy.
                if inline { planPopoverShown = false }
            }
            .onChange(of: isFocused) { _, focused in
                if focused { onInteract?() }
            }
            .onChange(of: session.effortPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: sandboxPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: mcpPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: planPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: session.modelPopover != nil) { _, shown in
                if shown { onInteract?() }
            }
            .onChange(of: session.filePicker != nil) { _, shown in
                if shown { onInteract?() }
            }
            .onChange(of: session.btwDrawer.isOpen) { _, open in
                if open { onInteract?() }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    onInteract?()
                }
            )
            .onAppear {
                syncPopoverCount()
                consumePendingPopover()
                btwHidesInspector = session.btwDrawer.isOpen
                session.setViewer(viewerID, visible: windowOnScreen)
            }
            .onChange(of: windowOnScreen) { _, onScreen in
                session.setViewer(viewerID, visible: onScreen)
            }
            .onChange(of: session.pendingPopover) { _, _ in
                consumePendingPopover()
            }
            .onChange(of: overviewHidesComposer) { _, hidden in
                if hidden {
                    session.effortPopoverShown = false
                    sandboxPopoverShown = false
                    session.dismissModelPopover()
                    session.dismissFilePicker()
                } else {
                    consumePendingPopover()
                }
            }
            .onDisappear {
                session.uiPopoverOpenCount = 0
                session.setViewer(viewerID, visible: nil)
            }
        }
    }

    private func syncPopoverCount() {
        session.uiPopoverOpenCount = (session.effortPopoverShown ? 1 : 0)
            + (sandboxPopoverShown ? 1 : 0)
            + (mcpPopoverShown ? 1 : 0)
            + (planPopoverShown ? 1 : 0)
    }

    /// A click on the strip's plan meter, or Cmd+Shift+K: the card where the pane has room
    /// for one, which stays put; else the popover.
    private func togglePlan(cardFits: Bool) {
        let action = PCodePlanPlacement.toggleAction(
            inline: inlinePlan,
            inlineExpanded: pane.inspectorState.isPlanExpanded,
            floatingShown: planPopoverShown)
        switch action {
        case .floating:
            PCodePlanCardLayout.toggle(
                pinned: &session.planCardPinned,
                popoverShown: &planPopoverShown,
                cardFits: cardFits)
        case .revealInline(let surface):
            pane.inspectorState.revealInlinePlan(surface)
        case .collapseInline:
            withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                pane.inspectorState.isPlanExpanded = false
            }
        }
    }

    /// The inspector's inline plan while the reader can see it.
    private var inlinePlan: PCodeInlinePlanSurface? {
        interactive && !btwHidesInspector ? inspectorInlinePlan : nil
    }

    /// The plan's checklist in the gutter beside the transcript, dressed as the composer card.
    private func planCard(maxListHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return PCodePlanListPanel(
            items: session.state.plan,
            maxListHeight: maxListHeight,
            onClose: { session.planCardPinned = false })
            .environment(\.pcodePlanTurnRunning, session.state.hasActiveTurn)
            .background(
                shape
                    .fill(cardSurfaceColor)
                    .modifier(PCodeComposerCardShadow(isDark: theme.isDark)))
            .overlay(
                shape
                    .strokeBorder(
                        surfaceColors.foreground.opacity(theme.isDark ? 0.11 : 0.12), lineWidth: 1)
                    .allowsHitTesting(false))
            .contentShape(shape)
    }

    private func consumePendingPopover() {
        guard interactive, let pending = session.pendingPopover else { return }
        if hasTitleControls && (pending == .sandbox || pending == .mcp) { return }
        if overviewHidesComposer && pending != .mcp {
            pane.agentsStore.overview.setComposerVisibleWhileDocked(true)
            return
        }
        if pending != .mcp && !composerCardMounted { return }
        session.pendingPopover = nil
        DispatchQueue.main.async {
            switch pending {
            case .model: session.openModelPicker()
            case .file: session.openFilePicker()
            case .effort: session.effortPopoverShown = true
            case .sandbox: sandboxPopoverShown = true
            case .mcp: mcpPopoverShown = true
            }
        }
    }

    /// Where this composer sends: the pane's own session, a Peek preview, or Conductor.
    private var destination: PCodeComposerDestination {
        if session.isConductor { return .conductor }
        if pausePolicy == .peek { return .peek(title: pane.title) }
        return .session
    }

    private var cardSurface: some View {
        PCodeComposerSurface(
            style: style, theme: theme, background: baseBackgroundNSColor,
            border: ruleTakesAccent ? Color(nsColor: theme.accent) : cardBorderColor,
            fadesRule: ruleTakesAccent && contrast != .increased)
            .allowsHitTesting(false)
    }

    /// The attachment menu, beside the text or in the toolbar under it. The toolbar keeps
    /// its buttons' places while dictation hides them, so its other controls don't shift.
    @ViewBuilder
    private func leadingControls(inToolbar: Bool, inlineAgents: Bool) -> some View {
        let dictating = dictation.isActive(for: session)
        if interactive && (inToolbar || !dictating) {
            HStack(spacing: 0) {
                messageMenu.padding(.leading, inToolbar ? 0 : style.buttonInsets.leading)
                if inlineAgents {
                    PCodeComposerAgentsButton(
                        pane: pane, session: session, agentsStore: pane.agentsStore, interactive: true,
                        canSwitchAgents: true, accent: theme.accent, isDark: theme.isDark,
                        workspace: workspace, compact: true)
                }
            }
            .modifier(PCodeHiddenInPlace(hidden: dictating))
        }
    }

    /// Context (when the controls row doesn't have it), microphone and send.
    @ViewBuilder
    private func trailingControls(inToolbar: Bool) -> some View {
        let dictating = dictation.isActive(for: session)
        if inToolbar || !dictating {
            HStack(spacing: 5) {
                if !contextAboveEditor, !activeContext.isEmpty {
                    PCodeContextUsageIndicator(raw: activeContext, scale: controlScale)
                }
                if showsMic {
                    PCodeDictationMicButton(session: session, scale: controlScale, interactive: interactive)
                }
                actionButton
            }
            .fixedSize()
            .padding(.trailing, inToolbar ? 0 : style.buttonInsets.trailing)
            .modifier(PCodeHiddenInPlace(hidden: dictating))
        }
    }

    private func composerCard(editorHeight: CGFloat, inlineButtons: Bool, inlineAgents: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: style.cornerRadius, style: style.cornerStyle)
        let destination = self.destination
        // Buttons stay on the last line as the text grows; Classic centers them.
        let buttonHeight = style != .classic ? style.oneLineHeight(font: typography.snapshot.proseNSFont()) : nil
        return VStack(spacing: 0) {
            HStack(alignment: style == .classic ? .center : .bottom, spacing: 0) {
                if inlineButtons {
                    leadingControls(inToolbar: false, inlineAgents: inlineAgents).frame(height: buttonHeight)
                }
                Group {
                    if interactive {
                        PCodeComposerEditor(
                            editor: session.editor,
                            foreground: theme.foreground,
                            accent: theme.accent,
                            contentHeight: $contentHeight,
                            isFocused: $isFocused,
                            placeholder: editorPlaceholder,
                            verticalInset: style.verticalInset)
                    } else {
                        let draft = session.textView?.string ?? ""
                        Text(draft.isEmpty ? editorPlaceholder : draft)
                            .lineLimit(draft.isEmpty ? 1 : nil)
                            .font(Font(PCodeTypography.shared.snapshot.proseNSFont()))
                            .foregroundStyle(
                                draft.isEmpty
                                    ? surfaceColors.foreground.opacity(0.38)
                                    : surfaceColors.foreground)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(.horizontal, PCodeComposerEditorView.horizontalInset + 5)
                            .padding(.vertical, style.verticalInset)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: max(style.minEditorHeight, editorHeight))
                .opacity(dictation.isActive(for: session) ? 0 : 1)
                .allowsHitTesting(!dictation.isActive(for: session))
                .background(alignment: .topLeading) {
                    if interactive, !session.isConductor {
                        // Floating cards consume clicks on their anchor. Keep it out of the text.
                        Color.clear
                            .frame(width: 1, height: 1)
                            .onAppear { session.filePickerAnchors += 1 }
                            .onDisappear {
                                session.filePickerAnchors -= 1
                                DispatchQueue.main.async {
                                    if session.filePickerAnchors == 0 { session.dismissFilePicker() }
                                }
                            }
                            .pickerPopover(session.filePicker, dismiss: { session.dismissFilePicker() }) { picker in
                                PCodeNativePickerView(
                                    picker: picker, title: "Insert File", icon: "at", shortcut: PCodeShortcutAction.insertFile.hint,
                                    placeholder: "Search files", rowText: PCodeNativePickerView.fileText)
                                    .frame(width: 380)
                            }
                    }
                }

                if inlineButtons { trailingControls(inToolbar: false).frame(height: buttonHeight) }
            }
            .overlay {
                if dictation.isActive(for: session) {
                    PCodeDictationBar(dictation: dictation, accent: theme.accent, scale: controlScale)
                        .padding(.horizontal, 12)
                }
            }
        }
        .contentShape(shape)
        .onTapGesture {
            guard interactive else { return }
            session.focus()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(destination.accessibilityLabel)
    }

    /// Composer controls follow a large reading font up a little (`controlScale`).
    private var controlScale: CGFloat {
        PCodeComposerToolbarLayout.controlScale(typographySize: typography.snapshot.size)
    }

    private var showsMic: Bool {
        interactive && speechPrefs.enabled && PCodeDictation.isSupported
    }

    /// The row above the editor at the widest density that fits. What its width depends on
    /// is read out here, above the candidates (see `PCodeComposerStripFit`).
    private func fittedStrip<Row: View>(
        ownsModel: Bool, @ViewBuilder row: @escaping (PCodeModelEffortRow?, Bool) -> Row
    ) -> some View {
        PCodeTranscriptLatestReader(pane: pane) { showsLatest in
            if ownsModel {
                PCodeModelEffortHost(
                    pane: pane, session: session, interactive: interactive, aboveEditor: true
                ) { modelControls in
                    PCodeComposerStripFit { HStack(spacing: 4) { row(modelControls, showsLatest) } }
                }
            } else {
                PCodeComposerStripFit { HStack(spacing: 4) { row(nil, showsLatest) } }
            }
        }
    }

    @ViewBuilder
    private func paneControls(
        width: CGFloat, canSwitchAgents: Bool, modelControls: PCodeModelEffortRow?
    ) -> some View {
        let status = session.composerStatus
        if let draftProject {
            // Yield the checkout label before truncating the model name.
            draftProject.pcodeIdealWidth(atMost: 220)
            if modelControls != nil && (!session.state.model.isEmpty || !pane.modelName.isEmpty) {
                Divider().frame(height: 14)
            }
        }
        if let modelControls {
            modelControls.layoutPriority(1)
        }
        if !session.isConductor {
            PCodeComposerAgentsButton(
                pane: pane, session: session, agentsStore: pane.agentsStore, interactive: interactive,
                canSwitchAgents: canSwitchAgents, accent: theme.accent, isDark: theme.isDark, workspace: workspace)
            if !hasTitleControls {
                PCodeStripDensityReader { sandboxButton(iconOnly: !$0.showsLabels) }
            }
        } else if interactive, let workspace {
            conductorNewButton(workspace: workspace, iconOnly: width < 500)
        }
        if draftMode == .shell {
            modeBadge(icon: "terminal", title: "Shell", tint: .orange)
        } else if draftMode == .command || draftMode == .unknownCommand {
            PCodeComposerCommandBadge(
                draft: session.draftCommand, recognized: draftMode == .command,
                catalog: session.completion.catalog, accent: theme.accent, isDark: theme.isDark)
                .pcodeIdealWidth(atMost: 140)
        }
        if status.sendModeOnce || status.sendMode != "steering" { sendModeButton(status: status) }
    }

    private var messageMenu: some View {
        Menu {
            if !session.isConductor {
                Button("Insert File…") { session.openFilePicker() }
            }
            Button("Paste Image") { _ = session.pasteImage(from: .general) }
            Button("Take Screenshot") { session.takeScreenshot() }
            Picker("Send Mode (Ctrl+S)", selection: Binding(
                get: { session.nextSendMode }, set: { selectSendMode($0) }
            )) {
                ForEach(PCodeComposerSession.sendModes, id: \.self) { mode in Text(mode).tag(mode) }
            }
        } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary).frame(width: 22, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Attachments and send mode").accessibilityLabel("Message options")
    }

    private func modeBadge(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 9.5 * controlScale, weight: .semibold))
            Text(title)
                .font(.system(size: 10.5 * controlScale, weight: .semibold))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(tint.opacity(0.95))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(tint.opacity(theme.isDark ? 0.16 : 0.12)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) command")
    }

    private var sandboxHelp: String {
        session.sandboxState.enabled
            ? "Filesystem & credential sandbox is on for this session (/sandbox)"
            : "Full local access — click to enable sandbox for this session (/sandbox)"
    }

    @ViewBuilder
    private func sandboxButton(iconOnly: Bool = false) -> some View {
        let sandbox = session.sandboxState
        let iconName = sandbox.locked
            ? "lock.shield.fill"
            : (sandbox.enabled ? "checkmark.shield" : "shield.slash")
        let labelText = sandbox.enabled ? "Sandbox" : "Full access"
        let pillTint: Color = sandbox.enabled ? .green : .primary
        let scale = controlScale
        let pill = HStack(spacing: 3.5) {
            Image(systemName: iconName)
                .font(.system(size: 10 * scale, weight: .semibold))
            if !iconOnly {
                Text(labelText)
                    .font(.system(size: 10.5 * scale, weight: .medium))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(sandbox.enabled ? pillTint : .secondary)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Access")
        .accessibilityValue(labelText)

        if interactive {
            Button { sandboxPopoverShown.toggle() } label: { pill }
                .modifier(PCodeComposerControl())
                .help(sandboxHelp)
                .floatingCard(isPresented: $sandboxPopoverShown, alignment: .trailing) {
                    PCodeSandboxPopover(session: session)
                }
        } else {
            pill
        }
    }

    private var conductorCanReset: Bool {
        let isFailed: Bool = {
            if case .failed = session.connection { return true }
            return false
        }()
        return (!pane.isBlank || isFailed) && (!session.isBusy || isFailed)
    }

    private var conductorClearHelp: String {
        if case .failed = session.connection { return "Clear the Conductor conversation and start fresh (/new)" }
        return session.isBusy
            ? "Wait for Conductor to finish or press Ctrl+C before clearing the conversation"
            : "Clear the Conductor conversation and start fresh (/new)"
    }

    @ViewBuilder
    private func conductorNewButton(workspace: PCodeWorkspace, iconOnly: Bool = false) -> some View {
        let canReset = conductorCanReset
        let scale = controlScale
        Button {
            workspace.newConductorConversation()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "eraser")
                    .font(.system(size: 10 * scale, weight: .medium))
                if !iconOnly {
                    Text("Clear")
                        .font(.system(size: 10.5 * scale, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(canReset ? Color.secondary : Color.secondary.opacity(0.5))
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(canReset ? 0.055 : 0.03)))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.primary.opacity(canReset ? 0.08 : 0.05), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canReset)
        .help(conductorClearHelp)
        .accessibilityLabel("Clear Conductor conversation")
    }

    @ViewBuilder
    private func sendModeButton(status: PCodeComposerStatus) -> some View {
        let labelText = status.sendModeOnce ? "\(status.sendMode) (once)" : status.sendMode
        let isInterrupt = status.sendMode == "interrupt"
        let pillTint: Color = isInterrupt
            ? .orange
            : (status.sendModeOnce ? Color(nsColor: theme.accent) : .primary)
        let pill = Text(labelText)
            .font(.system(size: 10.5 * controlScale, weight: labelText == "steering" ? .regular : .medium))
            .foregroundStyle(isInterrupt || status.sendModeOnce ? pillTint : .secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(pillTint.opacity(isInterrupt || status.sendModeOnce ? 0.09 : 0)))
            .contentShape(Capsule())
            .accessibilityLabel("Send mode")
            .accessibilityValue(labelText)

        if interactive {
            Button { session.cycleSendMode() } label: { pill }
                .modifier(PCodeComposerControl())
                .help("Send mode for the next message (Ctrl+S)")
        } else {
            pill
        }
    }

    /// Ctrl+S steps through the modes; the overflow menu picks one by stepping to it.
    private func selectSendMode(_ mode: String) {
        for _ in PCodeComposerSession.sendModes where session.nextSendMode != mode {
            session.cycleSendMode()
        }
    }

    /// What the overflow menu holds, read out on its button.
    static func overflowAccessibilityValue(
        layout: PCodeComposerToolbarLayout, sendMode: String, context: String?, effort: String?, access: String?
    ) -> String {
        var parts: [String] = []
        if layout.effort == .menu, let effort { parts.append("Thinking effort \(effort)") }
        if layout.access == .menu, let access { parts.append(access) }
        if !layout.sendModeInline { parts.append("Send mode \(sendMode)") }
        if !layout.contextInline, let context { parts.append("Context \(context)") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var actionButton: some View {
        let side = PCodeComposerToolbarLayout.buttonSide * controlScale
        if hasDraft {
            Button {
                session.submitCurrentDraft()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11.5 * controlScale, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: side, height: side)
                    .background(Circle().fill(Color(nsColor: theme.accent)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!interactive)
            .help(PCodeComposerCompaction.sendHelp(busy: session.isTurnRunning, sendMode: session.nextSendMode))
            .accessibilityLabel("Send")
            // The default send mode has no toolbar pill: a right click picks another.
            .contextMenu {
                if session.isTurnRunning, interactive {
                    Picker("Send Mode (Ctrl+S)", selection: Binding(
                        get: { session.nextSendMode },
                        set: { selectSendMode($0) }
                    )) {
                        ForEach(PCodeComposerSession.sendModes, id: \.self) { mode in
                            Text(mode).tag(mode)
                        }
                    }
                }
            }
        } else {
            Image(systemName: "arrow.up")
                .font(.system(size: 11.5 * controlScale, weight: .bold))
                .foregroundStyle(Color.primary.opacity(0.36))
                .frame(width: side, height: side)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .help("Type a message to send")
                .accessibilityElement()
                .accessibilityLabel("Send")
                .accessibilityValue("Nothing to send")
                .accessibilityAddTraits(.isButton)
        }
    }

    private func toastPill(_ toast: String) -> some View {
        Text(toast)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(surfaceColors.foreground.opacity(0.88))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(cardSurfaceColor)
                    .shadow(color: .black.opacity(theme.isDark ? 0.30 : 0.10), radius: 8, y: 2))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(surfaceColors.foreground.opacity(0.12), lineWidth: 1))
    }

    /// Startup and turn-error notices above the composer: approval, trust, host/agent failure, or interrupted/failed turn.
    /// Whether the peeked session has a finished answer, as its tree loads and changes.
    /// Nothing outside Peek, where the result is the transcript's footer.
    private var peekHasAnswerUpdates: AnyPublisher<Bool, Never> {
        guard onInteract != nil else { return Empty().eraseToAnyPublisher() }
        return pane.treeStore.$tree
            .map { PCodeSessionResults.hasAnswer(in: $0) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    @ViewBuilder private func cards(verticalPadding: CGFloat) -> some View {
        if let approval = session.pendingApproval {
            PCodeApprovalCard(approval: approval) { session.resolveApproval($0, id: approval.id) }
                .id(approval.id)
                .padding(.vertical, verticalPadding)
        }
        switch session.connection {
        case .needsTrust(let key, let code):
            PCodeComposerNotice(
                title: "Trust this repository?",
                detail: "\(key) ships code that runs at launch with your permissions: \(code.joined(separator: ", ")).",
                isError: false,
                actions: [
                    ("Trust", { session.answerTrust(true) }),
                    ("Not now", { session.answerTrust(false) }),
                ])
                .padding(.vertical, verticalPadding)
        case .failed(let message):
            let dismissAction: [(String, () -> Void)] = (interactive && workspace != nil && !pane.paneErrorDismissed)
                ? [("Dismiss", { workspace?.setErrorAcknowledged(true, row: .pane(pane)) })]
                : []
            PCodeComposerNotice(
                title: "Session host stopped",
                detail: message,
                isError: true,
                actions: [("Reopen", { session.triggerManualReopen() })] + dismissAction)
                .padding(.vertical, verticalPadding)
        default:
            if !session.state.startupError.isEmpty {
                let dismissAction: [(String, () -> Void)] = (interactive && workspace != nil && !pane.paneErrorDismissed)
                    ? [("Dismiss", { workspace?.setErrorAcknowledged(true, row: .pane(pane)) })]
                    : []
                PCodeComposerNotice(
                    title: "Agent startup failed",
                    detail: "\(session.state.startupError)\nChoose another model with /model.",
                    isError: true,
                    actions: dismissAction)
                    .padding(.vertical, verticalPadding)
            } else if interactive, let workspace {
                PCodeTurnFailureNotice(
                    workspace: workspace, pane: pane, session: session,
                    verticalPadding: verticalPadding)
            }
        }
    }
}

/// New sessions lead with where the prompt runs, followed by the model and effort.
struct PCodeDraftProjectControls: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession

    private var checkout: String {
        let branch = pane.sessionContext.branch
        if !branch.isEmpty { return branch }
        return workspace.info(for: pane)?.worktreeName ?? pane.worktreeName ?? ""
    }

    var body: some View {
        HStack(spacing: 0) {
            Button { workspace.openDirectoryPicker() } label: {
                Self.pillLabel(workspace.projectName(for: pane), systemImage: "folder")
            }
            .modifier(PCodeComposerControl())
            .help("\(workspace.projectPath(for: pane))\n" + PCodeShortcutAction.openProject.help("Choose project"))
            .layoutPriority(1)
            if session.canChooseWorktree {
                Menu {
                    Picker("Checkout", selection: $session.worktreeChoice) {
                        Text("Project Default").tag(PCodeComposerSession.WorktreeChoice.automatic)
                        Text("New Worktree").tag(PCodeComposerSession.WorktreeChoice.new)
                        Text("Main Checkout").tag(PCodeComposerSession.WorktreeChoice.main)
                    }
                    .pickerStyle(.inline)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Self.pillLabel(choiceLabel, systemImage: "arrow.triangle.branch")
                        Self.pillLabel(nil, systemImage: "arrow.triangle.branch")
                    }
                }
                .pcodeTitleBarLabelMenuStyle()
                .modifier(PCodeComposerControl())
                .accessibilityLabel("Checkout")
                .accessibilityValue(choiceLabel)
                .help(choiceLabel + (checkout.isEmpty ? "" : "\nLast reported branch: \(checkout)"))
            } else if !checkout.isEmpty {
                Label(checkout, systemImage: "arrow.triangle.branch")
                    .help(workspace.info(for: pane)?.workspace ?? pane.directory)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .controlSize(.small)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
    }

    /// The look both pickers share: icon, medium-weight title and a down chevron.
    private static func pillLabel(_ title: String?, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            if let title { Text(title).frame(minWidth: 28) }
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.5)
        }
        .padding(.horizontal, 8).padding(.vertical, 3.5)
        .contentShape(Capsule())
    }

    private var choiceLabel: String {
        // The last host's branch can outlive a checkout change while its replacement starts.
        switch session.worktreeChoice {
        case .automatic: return "Project Default"
        case .new: return "New Worktree"
        case .main: return "Main Checkout"
        }
    }
}

/// Copy and command helpers for inline composer notices when a turn fails because
/// provider credentials need reauthentication.
enum PCodeAuthFailurePresentation {
    static func displayName(for provider: String) -> String {
        let base = provider.split(separator: "@", maxSplits: 1).first.map(String.init) ?? provider
        switch base {
        case "google-cloud": return "Google Cloud"
        case "openai-codex": return "OpenAI Codex"
        case "claude": return "Claude Code"
        case "antigravity": return "Antigravity"
        case "grok": return "Grok Build"
        default: return base.isEmpty ? "Provider" : base
        }
    }

    static func title(for provider: String) -> String {
        "\(displayName(for: provider)) sign-in expired"
    }

    static func detail(for provider: String) -> String {
        let base = provider.split(separator: "@", maxSplits: 1).first.map(String.init) ?? provider
        if base == "google-cloud" {
            return "Sign in to refresh Google Cloud credentials and continue automatically, or reauthenticate in a terminal."
        }
        return "Sign in again to refresh \(displayName(for: provider)) credentials and continue from the last checkpoint."
    }

    static func loginCommand(for provider: String) -> String {
        "/login \(provider)"
    }
}

/// Inline notice shown above the composer when a session's last turn failed or was interrupted,
/// letting the user continue from the last checkpoint or dismiss the error state in one click.
private struct PCodeTurnFailureNotice: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    var verticalPadding: CGFloat = 0

    var body: some View {
        let resolution = workspace.statusResolution(for: .pane(pane))
        if resolution.activity == .failed {
            let authProvider = session.state.failedAuthProvider
            if !authProvider.isEmpty {
                PCodeComposerNotice(
                    title: PCodeAuthFailurePresentation.title(for: authProvider),
                    detail: PCodeAuthFailurePresentation.detail(for: authProvider),
                    isError: true,
                    actions: [
                        ("Sign in & Continue", {
                            session.sendSessionCommand(
                                PCodeAuthFailurePresentation.loginCommand(for: authProvider))
                        }),
                        ("Continue", { session.sendSessionCommand("/continue") }),
                        ("Dismiss", {
                            workspace.setErrorAcknowledged(true, row: .pane(pane))
                        }),
                    ])
                    .padding(.vertical, verticalPadding)
            } else {
                PCodeComposerNotice(
                    title: resolution.failureReason ?? "Last turn failed",
                    detail: "Continue from the last checkpoint, send a new message, or dismiss this alert.",
                    isError: true,
                    actions: [
                        ("Continue", { session.sendSessionCommand("/continue") }),
                        ("Dismiss", { workspace.setErrorAcknowledged(true, row: .pane(pane)) }),
                    ])
                    .padding(.vertical, verticalPadding)
            }
        }
    }
}

/// A native composer's completion menu, hung above the input card from where the
/// completed word starts, in the same rows as the terminal editor's (`PCodeCompletionList`).
/// Shared by the main composer and the `/btw` side chat's mini-composer.
struct PCodeComposerCompletionLayer: View {
    /// Sizing and row presentation worked out for the completion menu at the current
    /// card width, available vertical room, and typography.
    struct Layout: Equatable {
        let rowStyle: PCodeCompletionList.RowStyle
        let rowHeight: CGFloat
        let visibleRows: Int
        let size: CGSize
        let scrollable: Bool

        var isStacked: Bool { rowStyle == .stacked }
    }

    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var completion: PCodeComposerCompletion
    let maxWidth: CGFloat
    var maxHeight: CGFloat? = nil
    let anchorX: () -> CGFloat?
    let onAccept: (Int) -> Void
    @ObservedObject private var typography = PCodeTypography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: .topLeading) {
                if completion.isOpen {
                    // Read so a typography change redraws; fonts and colors are cached.
                    let _ = typography.snapshot
                    let style = PCodeCardStyle.current(ghostty.config)
                    let layout = Self.layout(
                        completion.rows,
                        fonts: style.fonts,
                        maxWidth: maxWidth,
                        maxHeight: maxHeight)
                    // The card's text starts at its own inset; the list's text lines up with the word.
                    let rawX = (anchorX() ?? 0)
                        - PCodeCompletionLayer.textInset - PCodeCompletionLayer.listPadding
                    let x = min(max(0, rawX), max(0, maxWidth - layout.size.width))
                    PCodeCompletionList(
                        rows: completion.rows.map { ($0.display, $0.meta) },
                        selected: completion.selected,
                        revision: completion.revision,
                        rowHeight: layout.rowHeight,
                        rowStyle: layout.rowStyle,
                        showsScrollIndicators: layout.scrollable,
                        onAccept: onAccept)
                        .frame(width: layout.size.width, height: layout.size.height)
                        .pcodeCardSurface(style)
                        // Not alignment guides: SwiftUI drops them on content inside
                        // an `if`, which hung the list down from the card's top-left.
                        .offset(x: x, y: -layout.size.height - PCodeCompletionLayer.margin)
                        .animation(PCodeCompletionLayer.resizeAnimation(reduceMotion: reduceMotion), value: layout.size)
                        .animation(PCodeCompletionLayer.resizeAnimation(reduceMotion: reduceMotion), value: x)
                        .transition(PCodeCompletionPopupTransition(
                            anchor: PCodeCompletionLayer.anchor(
                                CGPoint(x: x, y: -PCodeCompletionLayer.margin), in: layout.size),
                            upward: true,
                            reduceMotion: reduceMotion))
                }
            }
            .animation(
                PCodeCompletionLayer.visibilityAnimation(isOpen: completion.isOpen, reduceMotion: reduceMotion),
                value: completion.isOpen)
    }

    /// One dense inline row: a line of the card's body font and a little air.
    static func rowHeight(_ fonts: PCodeCardFonts) -> CGFloat {
        fonts.bodyLineHeight + 2 * PCodeCompletionLayer.rowPadding
    }

    /// One stacked row: name over description, with clear vertical separation between items.
    static func stackedRowHeight(_ fonts: PCodeCardFonts) -> CGFloat {
        fonts.bodyLineHeight + PCodeCompletionLayer.stackedLineSpacing + fonts.detailLineHeight
            + 2 * PCodeCompletionLayer.stackedRowPadding
    }

    /// Adaptive layout for the native composer's completion card: inline two-column rows
    /// when descriptions have room to stay readable, switching to stacked name-over-
    /// description rows when a narrow card or large font would squeeze descriptions short.
    static func layout(
        _ rows: [PCodeComposerCompletion.Row],
        fonts: PCodeCardFonts,
        maxWidth: CGFloat,
        maxHeight: CGFloat? = nil
    ) -> Layout {
        guard !rows.isEmpty else {
            return Layout(
                rowStyle: .inline(textWidth: 0),
                rowHeight: rowHeight(fonts),
                visibleRows: 0,
                size: .zero,
                scrollable: false)
        }

        let texts = rows.map(\.display)
        let metas = rows.map(\.meta)
        let hasMeta = metas.contains { !$0.isEmpty }
        let naturalTextWidth = PCodeCompletionLayer.textWidth(texts, fonts: fonts)
        let naturalInlineWidth = PCodeCompletionLayer.width(texts: texts, metas: metas, fonts: fonts)
        let inlineCardWidth = maxWidth > 0 ? min(naturalInlineWidth, maxWidth) : naturalInlineWidth

        let stacked: Bool
        if hasMeta, maxWidth > 0 {
            let horizontalInset = 2 * (PCodeCompletionLayer.textInset + PCodeCompletionLayer.listPadding)
            let innerWidth = max(0, inlineCardWidth - horizontalInset)
            let availableMetaWidth = innerWidth - naturalTextWidth - PCodeCompletionLayer.columnGap
            let metaColumns = PCodeCompletionLayer.columns(metas, max: PCodeCompletionLayer.maxMetaColumns)
            let naturalMetaWidth = ceil(metaColumns * fonts.detailAdvance)
            let minUsefulMetaWidth = ceil(CGFloat(PCodeCompletionLayer.minInlineMetaColumns) * fonts.detailAdvance)
            let requiredMetaWidth = min(naturalMetaWidth, minUsefulMetaWidth)
            stacked = availableMetaWidth < requiredMetaWidth
        } else {
            stacked = false
        }

        let rowStyle: PCodeCompletionList.RowStyle
        let cardWidth: CGFloat
        let heightPerRow: CGFloat
        let rowCap: Int

        if stacked {
            rowStyle = .stacked
            let naturalStackedWidth = PCodeCompletionLayer.stackedWidth(texts: texts, metas: metas, fonts: fonts)
            cardWidth = maxWidth > 0 ? min(naturalStackedWidth, maxWidth) : naturalStackedWidth
            heightPerRow = stackedRowHeight(fonts)
            rowCap = PCodeCompletionLayer.maxStackedRows
        } else {
            rowStyle = .inline(textWidth: naturalTextWidth)
            cardWidth = inlineCardWidth
            heightPerRow = rowHeight(fonts)
            rowCap = PCodeCompletionLayer.maxRows
        }

        let verticalChrome = 2 * PCodeCompletionLayer.listPadding
        let maxFittingRows: Int
        if let maxHeight {
            let usable = max(0, maxHeight - verticalChrome)
            maxFittingRows = max(1, Int(floor(usable / max(1, heightPerRow))))
        } else {
            maxFittingRows = rowCap
        }
        let visibleRows = min(rows.count, rowCap, maxFittingRows)
        let wantedHeight = CGFloat(visibleRows) * heightPerRow + verticalChrome
        let cardHeight = maxHeight.map { max(0, min(wantedHeight, $0)) } ?? wantedHeight
        let scrollable = rows.count > visibleRows || (maxHeight.map { wantedHeight > $0 } ?? false)

        return Layout(
            rowStyle: rowStyle,
            rowHeight: heightPerRow,
            visibleRows: visibleRows,
            size: CGSize(width: cardWidth, height: cardHeight),
            scrollable: scrollable)
    }
}

/// A card above the composer for a startup state, with optional buttons.
private struct PCodeComposerNotice: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let title: String
    let detail: String
    let isError: Bool
    let actions: [(String, () -> Void)]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(isError ? Color.red : Color.orange)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(surfaceColors.foreground.opacity(0.9))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(surfaceColors.foreground.opacity(0.65))
                    .lineLimit(8)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(action.0, action: action.1)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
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
