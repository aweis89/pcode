import AppKit
import Combine
import SwiftUI

/// Visual mode of the current draft text for subtle composer border and badge cues.
enum ComposerDraftMode: Equatable {
    case normal
    case shell
    /// The first word names a command (or alias) the catalog knows.
    case command
    /// A `/` word still being typed that some command name starts with.
    case partialCommand
    /// A finished `/` word no command answers to (`/wrong`, `/wrong args`).
    case unknownCommand

    var isCommand: Bool { self == .command || self == .partialCommand || self == .unknownCommand }

    /// Whether the strip above the editor carries a badge for it. A recognized command has
    /// none, so typing one never opens the strip.
    var showsBadge: Bool { self == .shell || self == .unknownCommand }

    static func classify(_ raw: String, catalog: CommandCatalog) -> Self {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .normal }
        if ComposerSession.isShellCommand(trimmed) { return .shell }
        guard trimmed.hasPrefix("/"), !ComposerSession.isPathPrompt(trimmed, catalog: catalog),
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
struct NativeSessionPaneContent: View {
    @Environment(\.pcodePalette) private var pcodePalette
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    @ObservedObject var agentUI: ActiveAgentsUIState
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
    /// every delta or merges them (`ComposerSession.setViewer`).
    @State private var viewerID = UUID()
    @State private var isFocused = false
    @State private var sandboxPopoverShown = false
    @State private var mcpPopoverShown = false
    /// The transcript's find bar is up, in the plan drawer's spot.
    @State private var findBarShown = false
    /// The tallest the open plan drawer has been. It grows with the plan but doesn't shrink
    /// until the drawer closes, so a short transcript below it is never pulled up.
    @State private var planDrawerInset: CGFloat = 0
    /// The plan the inspector shows inline (Activity, or the Files page before the first
    /// edit), mirrored from `pane.inspectorState`; the drawer defers to it.
    @State private var inspectorInlinePlan: InlinePlanSurface?
    /// An open `/btw` card hides the inspector, and the inline plan with it.
    @State private var btwHidesInspector = false
    /// Measured height of the upper transcript region below any attention banner,
    /// so the plan drawer never fills a short pane.
    @State private var transcriptHeight: CGFloat = 0
    /// Completions clear the whole frame, whether controls sit above or below the text.
    @State private var composerStackHeight: CGFloat = 0
    /// Horizontal offset of the text editor inside `ComposerFrame` (accounts for the leading `+` button).
    @State private var editorLeadingOffset: CGFloat = 0
    private static let composerFrameSpace = "pcode.composerFrame"
    @AppStorage(ComposerStyle.key) private var style = ComposerStyle.classic
    @AppStorage(ModelPlacement.key) private var placement = ModelPlacement.aboveEditor
    /// True while `composerCard` is mounted so deferred composer-anchored popovers wait for their anchor.
    @State private var composerCardMounted = false
    /// The reading column follows the font, and the plan drawer lines up with that column.
    @ObservedObject private var typography = Typography.shared
    /// Recording replaces the input visually, without unmounting its text view.
    @ObservedObject private var dictation = Dictation.shared
    @ObservedObject private var speechPrefs = SpeechPreferences.shared

    static let minFullCardWidth: CGFloat = 640

    /// The card's width given room: the prose column's, so replies sit square under the
    /// composer, but never too narrow for the toolbar's labels.
    static func cardWidth(for typography: TypographySnapshot) -> CGFloat {
        max(minFullCardWidth, TranscriptDocumentView.readingMeasures(for: typography).prose + 28)
    }
    static let horizontalPadding: CGFloat = 16
    static let cornerRadius: CGFloat = 15
    static let trayBottomPadding: CGFloat = 12
    /// Breathing room kept between the completion menu and the pane's top edge.
    static let completionTopMargin: CGFloat = 8
    /// Gap between the strip and the card in the tray's `VStack`.
    private static let stripCardSpacing: CGFloat = 6

    /// Animate composer height changes while editing, but snap straight to single-line
    /// height when clearing the draft (e.g. on submit) so the composer never lags behind the reply.
    static func editorHeightAnimation(hasDraft: Bool, reduceMotion: Bool) -> Animation? {
        hasDraft ? Motion.disclosure(reduceMotion: reduceMotion) : nil
    }

    /// Vertical room above `composerCard` inside a pane `paneHeight` tall, leaving the
    /// popup gap above the card and a small margin below the pane's top edge.
    static func completionMaxHeight(paneHeight: CGFloat, composerCardHeight: CGFloat) -> CGFloat {
        max(
            0,
            floor(paneHeight - trayBottomPadding - composerCardHeight
                - CompletionLayer.margin - completionTopMargin))
    }

    private var baseBackgroundNSColor: NSColor {
        surfaceBackground ?? NSColor(surfaceColors.background)
    }

    private var baseBackgroundColor: Color {
        Color(nsColor: baseBackgroundNSColor)
    }

    private var theme: TranscriptTheme {
        TranscriptTheme.make(
            background: baseBackgroundNSColor,
            foreground: NSColor(surfaceColors.foreground),
            palette: pcodePalette)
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
        interactive && onInteract == nil && WindowTitleBar.hasSessionControls(pane: pane, workspace: workspace)
    }

    private var sideInTitleBar: Bool { placement.showsSideInTitleBar(hasTitleControls: hasTitleControls) }

    private var editorPlaceholder: String {
        workspace?.sendsToEveryone(from: pane) == true ? ComposerSession.gridPlaceholder(ownPlaceholder) : ownPlaceholder
    }

    private var ownPlaceholder: String {
        if session.isTurnRunning { return SendMode(named: session.nextSendMode).placeholder() }
        return session.isConductor ? Conductor.composerPlaceholder : ComposerEditorView.placeholder
    }

    private var draftMode: ComposerDraftMode { session.draftMode }

    private var hasDraft: Bool { session.hasDraft }

    @Environment(\.colorSchemeContrast) private var contrast
    /// `.peek` inside a Peek card, which labels its composer's destination.
    @Environment(\.pcodeTranscriptPausePolicy) private var pausePolicy

    /// Flags what the draft is; an ordinary message keeps the style's own outline.
    private var draftTint: Color? {
        switch draftMode {
        case .shell:
            return Color.orange.opacity(theme.isDark ? 0.50 : 0.55)
        case .unknownCommand:
            return Color.red.opacity(theme.isDark ? 0.42 : 0.45)
        case .command:
            return Color(nsColor: theme.accent).opacity(contrast == .increased ? 0.9 : (isFocused ? 0.50 : 0.28))
        case .normal, .partialCommand:
            return nil
        }
    }

    private var showsActivityStrip: Bool {
        let status = session.composerStatus
        let hasBtw = !session.isConductor && !sideInTitleBar
            && (status.btwRunning > 0 || status.btwReady > 0 || session.btwThreadCount > 0
                || session.btwDrawer.isOpen)
        return status.busy
            || status.starting
            || MCPState.stripShowsIndicator(
                session.mcpState, hasTitleControls: hasTitleControls, isConductor: session.isConductor)
            || !session.state.plan.isEmpty
            || !status.cacheNote.isEmpty
            || status.steeringPending > 0
            || status.queued > 0
            || status.jobs > 0
            || !pane.commandsStore.postTurnFailedJobIDs.isEmpty
            || hasBtw
    }

    /// Style the model families we know (`claude-opus-5-5` → `Opus 5.5`, `gpt-6.3-astra`
    /// → `GPT-6.3 Astra`, `gemini-3.8-flash` → `Gemini 3.8 Flash`, `grok-4.7` → `Grok 4.7`)
    /// and keep any other ID intact. The provider is drawn beside it, and the tooltip keeps the raw ID.
    static func modelLabel(_ name: String) -> String {
        if name == AutoPickInfo.spec { return "Auto" }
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
        if name.hasPrefix("grok-") || (name.hasPrefix("gemini-") && name.dropFirst(7).first?.isNumber == true) {
            let words = name.split(separator: "-").map { word in
                word.first?.isNumber == true ? String(word) : word.capitalized
            }
            return words.joined(separator: " ")
        }
        return name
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

    private var activeContext: String {
        !session.state.context.isEmpty ? session.state.context : pane.contextUsage
    }

    /// The context meter rides the row above the editor when that row is shown;
    /// otherwise it stays in the card beside the send button.
    private var contextAboveEditor: Bool {
        !overviewHidesComposer && placement.showsAboveEditor(hasTitleControls: hasTitleControls)
    }

    private var draftProject: DraftProjectControls? {
        guard interactive, pane.isBlank, !session.isConductor, let workspace else { return nil }
        return DraftProjectControls(workspace: workspace, pane: pane, session: session)
    }

    var body: some View {
        GeometryReader { geometry in
            let maxEditor = max(40, geometry.size.height * 0.36)
            let editorHeight = min(maxEditor, contentHeight)
            let cardWidth = min(max(0, geometry.size.width - 2 * Self.horizontalPadding), Self.cardWidth(for: typography.snapshot))
            // The menu opens above the card: count everything between that and the pane's edge.
            let measuredCardHeight = (composerStackHeight > 0 ? composerStackHeight : editorHeight)
                + style.trayBottomPadding - Self.trayBottomPadding
            let completionMaxHeight: CGFloat? = geometry.size.height > 0
                ? Self.completionMaxHeight(
                    paneHeight: geometry.size.height,
                    composerCardHeight: measuredCardHeight)
                : nil
            let inPeek = onInteract != nil
            let showsResult = SessionResultPlacement.applies(
                interactive: interactive, isConductor: session.isConductor,
                inPeek: inPeek, isBlank: pane.isBlank)
            // Peek leads with the narrow result of a finished session; the transcript stays
            // mounted under it and one click away.
            let peekResult = PeekResultPlacement.applies(
                inPeek: inPeek, interactive: interactive, isConductor: session.isConductor,
                isBlank: pane.isBlank, isRunning: pane.isTurnInFlight,
                hasAnswer: peekHasAnswer,
                readingTranscript: peekReadsTranscript)
            let workerID = showsResult && !peekResult ? agentUI.selectedAgentID : nil
            let showsPlanDrawer = workerID == nil && interactive && !peekResult && PlanPlacement.showsDrawer(
                open: session.planDrawerOpen, hasPlan: !session.state.plan.isEmpty,
                inlineVisible: inlinePlan != nil, finding: findBarShown)
            // A pane made shorter caps the drawer lower than it has been.
            let drawerLimit = PlanDrawerLayout.listMaxHeight(transcriptHeight: transcriptHeight)
                .map { $0 + PlanDrawerLayout.chromeHeight } ?? 0
            let hideComposer = overviewHidesComposer
            let showStrip = workerID != nil || (!hideComposer && placement.showsAboveEditor(hasTitleControls: hasTitleControls))
                || showsActivityStrip || draftProject != nil || session.isConductor || !hasTitleControls
                || draftMode.showsBadge || session.composerStatus.sendModeOnce || session.nextSendMode != "steering"
            let noticeVerticalPadding: CGFloat = (hideComposer && !showsActivityStrip) ? 6 : 0
            VStack(spacing: 0) {
                // Upper region: transcript, ending cleanly above the composer tray.
                ZStack(alignment: .bottom) {
                    // One view of a session: the transcript, ending in the session's result
                    // (`TranscriptResultFooter`). In Peek the result is laid over the
                    // transcript, which stays mounted so its pin, answer hold and scroll
                    // position are exactly as the reader left them.
                    ActiveAgentsPaneLayer(
                        pane: pane,
                        selectedID: workerID,
                        theme: theme
                    ) {
                        VStack(spacing: 0) {
                            if showsResult, let workspace {
                                SessionAttentionHost(workspace: workspace, pane: pane)
                            }
                            MainWindowTranscriptView(
                                sessionID: pane.sessionID,
                                hostID: session.hostID,
                                bottomContentInset: 0,
                                topContentInset: showsPlanDrawer ? min(planDrawerInset, drawerLimit) : 0,
                                nativePane: pane,
                                surfaceBackground: surfaceBackground,
                                showsResultFooter: showsResult)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { transcriptHeight = $0 }
                                .peekTopFade(baseBackgroundColor, shown: inPeek && !findBarShown)
                                .overlay {
                                    planDrawer(
                                        shown: showsPlanDrawer, width: cardWidth, paneWidth: geometry.size.width)
                                }
                        }
                    }
                    .environment(\.pcodeWindowOnScreen, windowOnScreen && !peekResult)
                    .opacity(peekResult ? 0 : 1)
                    .allowsHitTesting(!peekResult)
                    .accessibilityHidden(peekResult)

                    if peekResult, let workspace {
                        PeekResultView(
                            pane: pane, workspace: workspace, theme: theme
                        ) { peekReadsTranscript = true }
                        .peekTopFade(baseBackgroundColor)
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
                            ConductorEmptyView(
                                workspace: workspace, transcript: session.transcript, theme: theme)
                                .transition(.opacity)
                        } else {
                            EmptyPaneView(
                                workspace: workspace, pane: pane, transcript: session.transcript, theme: theme)
                                .transition(.opacity)
                        }
                    }
                }
                .animation(
                    Motion.overlay(isOpen: pane.isBlank, reduceMotion: reduceMotion),
                    value: pane.isBlank)
                .zIndex(0)

                // Lower region: opaque composer tray (popovers overflow upward over the transcript).
                VStack(spacing: Self.stripCardSpacing) {
                    cards(
                        verticalPadding: noticeVerticalPadding, paneHeight: geometry.size.height,
                        showsQuestion: interactive)
                    if workerID == nil, !hideComposer, let edit = session.promptEdit {
                        PromptEditBar(session: session, edit: edit)
                    }
                    if workerID == nil, !hideComposer, !session.quotes.isEmpty {
                        ComposerQuoteList(quotes: session.quotes, accent: Color(nsColor: theme.accent)) { quote in
                            session.quotes.removeAll { $0.id == quote.id }
                            session.focus()
                        }
                    }
                    if workerID == nil, !hideComposer, !session.draftImages.isEmpty || !session.draftLines.isEmpty {
                        ComposerAttachmentStrip(session: session, theme: theme) { reference in
                            pane.openFileInInspector(
                                path: reference.file(in: session.referenceDirectory()).path,
                                line: reference.lines.lowerBound, endLine: reference.lines.upperBound)
                        }
                    }
                    let ownsModel = !hideComposer && placement.showsAboveEditor(hasTitleControls: hasTitleControls)
                    let parts = ComposerPlacement(
                        style: style, scale: controlScale, buttonsFit: style.buttonsInToolbar(cardWidth: cardWidth),
                        controlsJoinEditor: ownsModel, hasEditor: !hideComposer)
                    ComposerFrame(
                        placement: parts,
                        surface: ComposerSurface(
                            style: style, theme: theme, background: baseBackgroundNSColor,
                            focused: isFocused, tint: draftTint),
                        showsControls: showStrip, showsButtons: workerID == nil, showsEditor: !hideComposer,
                        dictation: dictation.isActive(for: session) ? dictation : nil, dictationAccent: theme.accent,
                        onStop: session.isTurnRunning && interactive ? { session.cancel() } : nil,
                        hidesControlsFromAccessibility: !showsActivityStrip && !interactive
                    ) {
                        fittedStrip(ownsModel: workerID == nil && ownsModel) { modelControls, showsLatest in
                            if let workerID {
                                WorkerDestination(pane: pane, store: pane.agentsStore, id: workerID)
                                    .pcodeIdealWidth(atMost: 260)
                                    .layoutPriority(1)
                            } else if !hideComposer {
                                paneControls(
                                    width: cardWidth, canSwitchAgents: showsResult, modelControls: modelControls)
                            }
                            NativeActivityStrip(
                                pane: pane,
                                hasTitleControls: hasTitleControls,
                                sideInTitleBar: sideInTitleBar,
                                status: session.composerStatus,
                                tasks: session.state.plan,
                                mcp: session.mcpState,
                                mcpPopoverShown: $mcpPopoverShown,
                                planShown: showsPlanDrawer || inlinePlan != nil,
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
                                onTogglePlan: interactive ? { togglePlan() } : nil,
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
                    } leading: {
                        leadingControls(inlineAgents: !showStrip && showsResult)
                    } trailing: {
                        trailingControls
                    } editor: {
                        Group {
                            if let workerID {
                                WorkerComposer(
                                    pane: pane, store: pane.agentsStore, id: workerID, theme: theme,
                                    maxHeight: maxEditor, isFocused: $isFocused, style: style)
                                    .id(workerID)
                            } else {
                                composerCard(
                                    editorHeight: editorHeight, placement: parts,
                                    inlineAgents: !showStrip && showsResult)
                            }
                        }
                        .onAppear {
                            composerCardMounted = true
                            consumePendingPopover()
                        }
                        .onDisappear { composerCardMounted = false }
                    }
                    .coordinateSpace(name: Self.composerFrameSpace)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerStackHeight = $0 }
                    .overlay(alignment: .topLeading) {
                        if interactive, workerID == nil, !hideComposer {
                            ComposerCompletionLayer(
                                completion: session.completion,
                                maxWidth: cardWidth,
                                maxHeight: completionMaxHeight,
                                anchorX: { session.menuAnchorX(leadingOffset: editorLeadingOffset) },
                                onAccept: { session.takeRow($0) })
                        }
                    }
                }
                .frame(width: cardWidth)
                .overlay(alignment: .top) {
                    // The guide sits on the ZStack: SwiftUI drops one on content inside an `if`.
                    ZStack {
                        if let toast = session.toast {
                            toastPill(toast)
                                .fixedSize(horizontal: false, vertical: true)
                                .allowsHitTesting(session.toastAction != nil)
                                .transition(Motion.toastTransition(reduceMotion: reduceMotion))
                        } else if interactive, let fork = session.backgroundFork {
                            BackgroundForkLine(
                                fork: fork, foreground: surfaceColors.foreground, accent: Color(nsColor: theme.accent),
                                workspace: quickKeysWorkspace, pane: pane)
                                .modifier(ToastPill(surface: cardSurfaceColor, isDark: theme.isDark))
                                .transition(Motion.toastTransition(reduceMotion: reduceMotion))
                        } else if interactive, let suggestion = dictation.suggestion(for: session) {
                            // The user just fixed a dictated word: offer to remember it.
                            DictationSuggestionChip(
                                offer: suggestion.offer, foreground: surfaceColors.foreground,
                                surface: cardSurfaceColor, accent: theme.accent, isDark: theme.isDark)
                                .fixedSize(horizontal: false, vertical: true)
                                .transition(Motion.toastTransition(reduceMotion: reduceMotion))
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
                            key: InspectorOverlayBottomInsetKey.self,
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
                Motion.toast(isVisible: session.toast != nil, reduceMotion: reduceMotion),
                value: session.toast)
            .animation(
                Motion.toast(isVisible: session.backgroundFork != nil, reduceMotion: reduceMotion),
                value: session.backgroundFork != nil)
            .animation(
                Motion.toast(isVisible: dictation.suggestion != nil, reduceMotion: reduceMotion),
                value: dictation.suggestion)
            .animation(Motion.micro(reduceMotion: reduceMotion), value: isFocused)
            .animation(Motion.micro(reduceMotion: reduceMotion), value: draftMode)
            .onReceive(peekHasAnswerUpdates) { peekHasAnswer = $0 }
            .onChange(of: session.mcpState.shouldShowIndicator) { _, visible in
                if !visible { mcpPopoverShown = false }
            }
            .onChange(of: session.planToggleToken) { _, _ in
                if interactive { togglePlan() }
            }
            .onReceive(pane.inspectorState.$visibleInlinePlan) { inspectorInlinePlan = $0 }
            .onReceive(session.transcript.$findBarShown) { findBarShown = $0 }
            .onReceive(session.btwDrawer.$visible.combineLatest(session.btwDrawer.$thread)
                .map { visible, thread in visible && thread != nil }.removeDuplicates()
            ) { open in
                if open != btwHidesInspector { btwHidesInspector = open }
            }
            .onChange(of: isFocused) { _, focused in
                if focused { onInteract?() }
            }
            .onChange(of: sandboxPopoverShown) { _, shown in
                syncPopoverCount()
                if shown { onInteract?() }
            }
            .onChange(of: mcpPopoverShown) { _, shown in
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
        session.uiPopoverOpenCount = (sandboxPopoverShown ? 1 : 0)
            + (mcpPopoverShown ? 1 : 0)
    }

    /// A click on the strip's plan meter, or Cmd+Shift+K: the inspector's plan where it is
    /// in view, else the drawer.
    private func togglePlan() {
        let action = PlanPlacement.toggleAction(
            inline: inlinePlan,
            inlineExpanded: pane.inspectorState.isPlanExpanded)
        switch action {
        case .drawer:
            if session.transcript.dismissFindBar() {
                // Find had the drawer's spot: asking for the plan always shows it.
                session.planDrawerOpen = true
            } else {
                session.planDrawerOpen.toggle()
            }
        case .revealInline:
            pane.inspectorState.revealInlinePlan()
        case .collapseInline:
            withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) {
                pane.inspectorState.isPlanExpanded = false
            }
        }
    }

    /// The inspector's inline plan while the reader can see it.
    private var inlinePlan: InlinePlanSurface? {
        interactive && !btwHidesInspector ? inspectorInlinePlan : nil
    }

    /// The plan's drawer, hanging from the top of the transcript over its oldest lines.
    /// Clipped there, so it slides out from under the title bar (or the attention banner).
    private func planDrawer(shown: Bool, width: CGFloat, paneWidth: CGFloat) -> some View {
        ZStack(alignment: .top) {
            if shown, let maxListHeight = PlanDrawerLayout.listMaxHeight(transcriptHeight: transcriptHeight) {
                PlanDrawer(
                    items: session.state.plan,
                    maxListHeight: maxListHeight,
                    contentInset: PlanDrawerLayout.contentInset(
                        paneWidth: paneWidth, drawerWidth: width, typography: typography.snapshot),
                    onClose: { session.planDrawerOpen = false })
                    .environment(\.pcodePlanTurnRunning, session.state.hasActiveTurn)
                    .frame(width: width)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        planDrawerInset = max(planDrawerInset, height)
                    }
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .animation(Motion.popover(isOpen: shown, reduceMotion: reduceMotion), value: shown)
        .onChange(of: shown) { _, shown in
            if !shown { planDrawerInset = 0 }
        }
    }

    private func consumePendingPopover() {
        guard interactive, let pending = session.pendingPopover else { return }
        if hasTitleControls && pending.titleCard != nil { return }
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
            case .sandbox: sandboxPopoverShown = true
            case .mcp: mcpPopoverShown = true
            case .info: break  // Only the title bar has it.
            }
        }
    }

    /// Where this composer sends: the pane's own session, a Peek preview, or Conductor.
    private var destination: ComposerDestination {
        if session.isConductor { return .conductor }
        if pausePolicy == .peek { return .peek(title: pane.title) }
        return .session
    }

    /// The window whose Quick Keys can press this composer's controls.
    private var quickKeysWorkspace: Workspace? { interactive && !session.isConductor ? workspace : nil }

    /// The attachment menu.
    @ViewBuilder
    private func leadingControls(inlineAgents: Bool) -> some View {
        if interactive {
            HStack(spacing: 0) {
                messageMenu.quickCornerBadge(.app(.insertFile), in: quickKeysWorkspace, pane: pane)
                if inlineAgents {
                    ComposerAgentsButton(
                        pane: pane, session: session, agentsStore: pane.agentsStore, interactive: true,
                        canSwitchAgents: true, accent: theme.accent, isDark: theme.isDark,
                        workspace: workspace, compact: true)
                }
            }
        }
    }

    /// Vi mode badge (when enabled), context (when the controls row doesn't have it), microphone and send.
    private var trailingControls: some View {
        HStack(spacing: 5) {
            if interactive, let viMode = session.viMode {
                ComposerViModeBadge(
                    mode: viMode, accent: theme.accent, isDark: theme.isDark, scale: controlScale)
            }
            if !contextAboveEditor, !activeContext.isEmpty {
                ContextUsageIndicator(raw: activeContext, scale: controlScale)
            }
            if showsMic {
                DictationMicButton(session: session, scale: controlScale, interactive: interactive)
                    .quickCornerBadge(.app(.dictate), in: quickKeysWorkspace, pane: pane)
            }
            actionButton
        }
    }

    private func composerCard(
        editorHeight: CGFloat, placement: ComposerPlacement, inlineAgents: Bool
    ) -> some View {
        ComposerEditorRow(
            placement: placement, height: .measured(editorHeight),
            dictating: dictation.isActive(for: session),
            onTap: { if interactive { session.focus() } }
        ) {
            leadingControls(inlineAgents: inlineAgents)
        } trailing: {
            trailingControls
        } editor: {
            Group {
                if interactive {
                    ComposerEditor(
                        editor: session.editor,
                        foreground: theme.foreground,
                        accent: theme.accent,
                        contentHeight: $contentHeight,
                        isFocused: $isFocused,
                        placeholder: editorPlaceholder,
                        verticalInset: style.verticalInset)
                } else {
                    ComposerStaticText(
                        text: session.textView?.string ?? "", placeholder: editorPlaceholder, style: style)
                }
            }
            .onGeometryChange(for: CGFloat.self) {
                $0.frame(in: .named(Self.composerFrameSpace)).minX
            } action: { offset in
                if abs(offset - editorLeadingOffset) > 0.5 { editorLeadingOffset = offset }
            }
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
                            NativePickerView(
                                picker: picker, title: "Insert File", icon: "at", shortcut: ShortcutAction.insertFile.hint,
                                placeholder: "Search files", rowText: NativePickerView.fileText)
                                .frame(width: 380)
                        }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(destination.accessibilityLabel)
    }

    /// Composer controls follow a large reading font up a little (`controlScale`).
    private var controlScale: CGFloat {
        ComposerToolbarLayout.controlScale(typographySize: typography.snapshot.size)
    }

    private var showsMic: Bool {
        interactive && speechPrefs.enabled && Dictation.isSupported
    }

    /// The row above the editor at the widest density that fits. What its width depends on
    /// is read out here, above the candidates (see `ComposerStripFit`).
    private func fittedStrip<Row: View>(
        ownsModel: Bool, @ViewBuilder row: @escaping (ModelEffortRow?, Bool) -> Row
    ) -> some View {
        // Dictation's bar covers the row.
        TranscriptLatestReader(pane: pane, rowHidden: dictation.isActive(for: session)) { showsLatest in
            if ownsModel {
                ModelEffortHost(
                    pane: pane, session: session, interactive: interactive, aboveEditor: true
                ) { modelControls in
                    ComposerStripFit { HStack(spacing: 4) { row(modelControls, showsLatest) } }
                }
            } else {
                ComposerStripFit { HStack(spacing: 4) { row(nil, showsLatest) } }
            }
        }
    }

    @ViewBuilder
    private func paneControls(
        width: CGFloat, canSwitchAgents: Bool, modelControls: ModelEffortRow?
    ) -> some View {
        let status = session.composerStatus
        if let draftProject {
            // Yield the checkout label before truncating the model name.
            // Ahead of the row's spacer, which would otherwise take half the free room.
            draftProject.pcodeIdealWidth(atMost: 330).layoutPriority(0.5)
            if modelControls != nil && (!session.state.model.isEmpty || !pane.modelName.isEmpty) {
                Divider().frame(height: 14)
            }
        }
        if let modelControls {
            modelControls.quickCornerBadge(.app(.modelPicker), in: quickKeysWorkspace, pane: pane).layoutPriority(1)
            if draftProject != nil { CompareModelsControl(session: session) }
        }
        if !session.isConductor {
            ComposerAgentsButton(
                pane: pane, session: session, agentsStore: pane.agentsStore, interactive: interactive,
                canSwitchAgents: canSwitchAgents, accent: theme.accent, isDark: theme.isDark, workspace: workspace)
                .quickCornerBadge(.app(.nextAgent), in: pane.agentsStore.agents.isEmpty ? nil : quickKeysWorkspace, pane: pane)
            if !hasTitleControls {
                StripDensityReader { sandboxButton(iconOnly: !$0.showsLabels) }
            }
        } else if interactive, let workspace {
            conductorNewButton(workspace: workspace, iconOnly: width < 500)
        }
        if draftMode == .shell {
            StripDensityReader { density in
                modeBadge(icon: "terminal", title: "Shell", tint: .orange, compact: !density.showsLabels)
            }
        } else if draftMode == .unknownCommand {
            ComposerUnknownCommandBadge(
                draft: session.draftCommand, catalog: session.completion.catalog, isDark: theme.isDark)
        }
        if status.sendModeOnce || status.sendMode != "steering" {
            StripDensityReader { density in
                sendModeButton(status: status, density: density)
            }
        }
    }

    private var messageMenu: some View {
        Menu {
            if !session.isConductor {
                Button("Insert File…") { session.openFilePicker() }
            }
            Button("Paste Image") { session.pasteImage(from: .general, notifyIfEmpty: true) }
            Button("Take Screenshot") { session.takeScreenshot() }
            Picker("Send Mode (Ctrl+S)", selection: Binding(
                get: { session.nextSendMode }, set: { session.selectSendMode($0) }
            )) {
                ForEach(SendMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode.rawValue) }
            }
        } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary).frame(width: 22, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Attachments and send mode").accessibilityLabel("Message options")
    }

    private func modeBadge(icon: String, title: String, tint: Color, compact: Bool = false) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 9.5 * controlScale, weight: .semibold))
            if !compact {
                Text(title)
                    .font(.system(size: Typography.secondarySize * controlScale, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(tint.opacity(0.95))
        .padding(.horizontal, compact ? 5.5 : 7)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(tint.opacity(theme.isDark ? 0.16 : 0.12)))
        .help("\(title) command")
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
        let labelText = sandbox.label
        let pillTint: Color = sandbox.enabled ? .green : .primary
        let scale = controlScale
        let pill = HStack(spacing: 3.5) {
            Image(systemName: iconName)
                .font(.system(size: 10 * scale, weight: .semibold))
            if !iconOnly {
                Text(labelText)
                    .font(.system(size: Typography.secondarySize * scale, weight: .medium))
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
                .modifier(ComposerControl())
                .help(sandboxHelp)
                .floatingCard(isPresented: $sandboxPopoverShown, alignment: .trailing) {
                    SandboxPopover(session: session)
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
    private func conductorNewButton(workspace: Workspace, iconOnly: Bool = false) -> some View {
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
                        .font(.system(size: Typography.secondarySize * scale, weight: .medium))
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

    /// Label for `sendModeButton` at `density`, or nil when compacting to its symbol.
    static func sendModeLabel(mode: String, once: Bool, density: ComposerStripDensity) -> String? {
        switch density {
        case .full: once ? "\(mode) (once)" : mode
        case .compact, .tight: once ? "\(mode) 1×" : mode
        case .snug, .minimal: nil
        }
    }

    @ViewBuilder
    private func sendModeButton(status: ComposerStatus, density: ComposerStripDensity = .full) -> some View {
        let fullLabel = status.sendModeOnce ? "\(status.sendMode) (once)" : status.sendMode
        let visibleLabel = Self.sendModeLabel(mode: status.sendMode, once: status.sendModeOnce, density: density)
        let isInterrupt = status.sendMode == "interrupt"
        let pillTint: Color = isInterrupt
            ? .orange
            : (status.sendModeOnce ? Color(nsColor: theme.accent) : .primary)
        let pill = HStack(spacing: 3) {
            if let visibleLabel {
                Text(visibleLabel)
                    .font(.system(
                        size: Typography.secondarySize * controlScale,
                        weight: fullLabel == "steering" ? .regular : .medium))
                    .lineLimit(1)
            } else {
                Image(systemName: SendMode(named: status.sendMode).symbol)
                    .font(.system(size: 9.5 * controlScale, weight: .semibold))
                if status.sendModeOnce {
                    Text("1×")
                        .font(.system(size: Typography.secondarySize * controlScale, weight: .medium))
                        .lineLimit(1)
                }
            }
        }
        .foregroundStyle(isInterrupt || status.sendModeOnce ? pillTint : .secondary)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, visibleLabel == nil ? 5.5 : 7)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(pillTint.opacity(isInterrupt || status.sendModeOnce ? 0.09 : 0)))
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Send mode")
        .accessibilityValue(fullLabel)

        if interactive {
            Button { session.cycleSendMode() } label: { pill }
                .modifier(ComposerControl())
                .help("Send mode: \(fullLabel) (Ctrl+S)")
        } else {
            pill
        }
    }

    /// What the overflow menu holds, read out on its button.
    static func overflowAccessibilityValue(
        layout: ComposerToolbarLayout, sendMode: String, context: String?, effort: String?, access: String?
    ) -> String {
        var parts: [String] = []
        if layout.effort == .menu, let effort { parts.append("Thinking effort \(effort)") }
        if layout.access == .menu, let access { parts.append(access) }
        if !layout.sendModeInline { parts.append("Send mode \(sendMode)") }
        if !layout.contextInline, let context { parts.append("Context \(context)") }
        return parts.joined(separator: ", ")
    }

    private var actionButton: some View {
        ModeSendButton(
            canSend: hasDraft,
            mode: session.isTurnRunning && interactive ? SendMode(named: session.nextSendMode) : nil,
            ignoresMode: draftMode != .normal,
            accent: theme.accent, scale: controlScale,
            onSelect: { session.selectSendMode($0.rawValue) },
            onSend: { session.submitCurrentDraft() })
            .disabled(!interactive)
    }

    private func toastPill(_ toast: String) -> some View {
        HStack(spacing: 8) {
            Text(toast)
                .foregroundStyle(surfaceColors.foreground.opacity(0.72))
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let action = session.toastAction {
                Button(action.title) { session.performToastAction() }
                    .buttonStyle(.plain)
                    .fontWeight(.medium)
                    .foregroundStyle(Color(nsColor: theme.accent))
                    .fixedSize()
            }
        }
        .modifier(ToastPill(surface: cardSurfaceColor, isDark: theme.isDark))
    }

    /// Startup and turn-error notices above the composer: approval, trust, host/agent failure, or interrupted/failed turn.
    /// Whether the peeked session has a finished answer, as its tree loads and changes.
    /// Nothing outside Peek, where the result is the transcript's footer.
    private var peekHasAnswerUpdates: AnyPublisher<Bool, Never> {
        guard onInteract != nil else { return Empty().eraseToAnyPublisher() }
        return pane.treeStore.$tree
            .map { SessionResults.hasAnswer(in: $0) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    @ViewBuilder private func cards(verticalPadding: CGFloat, paneHeight: CGFloat, showsQuestion: Bool) -> some View {
        if let approval = session.pendingApproval {
            ApprovalCard(approval: approval) { session.resolveApproval($0, id: approval.id) }
                .id(approval.id)
                .padding(.vertical, verticalPadding)
        } else if showsQuestion, let workspace {
            SessionQuestionHost(
                workspace: workspace, pane: pane,
                maxHeight: max(120, min(320, paneHeight * 0.4)),
                verticalPadding: verticalPadding)
        }
        switch session.connection {
        case .needsTrust(let key, let code):
            ComposerNotice(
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
            ComposerNotice(
                title: session.projectMissing ? "Project folder was deleted" : "Session host stopped",
                detail: message,
                isError: !session.projectMissing,
                actions: (session.projectMissing ? [] : [("Reopen", { session.triggerManualReopen() })])
                    + dismissAction)
                .padding(.vertical, verticalPadding)
        default:
            if !session.state.startupError.isEmpty {
                let dismissAction: [(String, () -> Void)] = (interactive && workspace != nil && !pane.paneErrorDismissed)
                    ? [("Dismiss", { workspace?.setErrorAcknowledged(true, row: .pane(pane)) })]
                    : []
                ComposerNotice(
                    title: "Agent startup failed",
                    detail: "\(session.state.startupError)\nChoose another model with /model.",
                    isError: true,
                    actions: dismissAction)
                    .padding(.vertical, verticalPadding)
            } else if interactive, let workspace {
                if draftProject != nil {
                    WorktreeOffer(
                        workspace: workspace, pane: pane, session: session,
                        verticalPadding: verticalPadding)
                }
                TurnFailureNotice(
                    workspace: workspace, pane: pane, session: session,
                    verticalPadding: verticalPadding)
            }
        }
    }
}

/// Copy and command helpers for inline composer notices when a turn fails because
/// provider credentials need reauthentication.
enum AuthFailurePresentation {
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
private struct TurnFailureNotice: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    var verticalPadding: CGFloat = 0

    var body: some View {
        let resolution = workspace.statusResolution(for: .pane(pane))
        if resolution.activity == .failed, !session.continueWaiting {
            let authProvider = session.state.failedAuthProvider
            if !authProvider.isEmpty {
                ComposerNotice(
                    title: AuthFailurePresentation.title(for: authProvider),
                    detail: AuthFailurePresentation.detail(for: authProvider),
                    isError: true,
                    actions: [
                        ("Sign in & Continue", {
                            session.sendSessionCommand(
                                AuthFailurePresentation.loginCommand(for: authProvider))
                        }),
                        ("Continue", { session.continueFailedTurn() }),
                        ("Dismiss", {
                            workspace.setErrorAcknowledged(true, row: .pane(pane))
                        }),
                    ])
                    .padding(.vertical, verticalPadding)
            } else {
                ComposerNotice(
                    title: resolution.failureReason ?? "Last turn failed",
                    detail: "Continue from the last checkpoint, send a new message, or dismiss this alert.",
                    isError: true,
                    actions: [
                        ("Continue", { session.continueFailedTurn() }),
                        ("Dismiss", { workspace.setErrorAcknowledged(true, row: .pane(pane)) }),
                    ])
                    .padding(.vertical, verticalPadding)
            }
        }
    }
}

/// A native composer's completion menu, hung above the input card from where the
/// completed word starts, in the same rows as the terminal editor's (`CompletionList`).
/// Shared by the main composer and the `/btw` side chat's mini-composer.
struct ComposerCompletionLayer: View {
    /// Sizing and row presentation worked out for the completion menu at the current
    /// card width, available vertical room, and typography.
    struct Layout: Equatable {
        let rowStyle: CompletionList.RowStyle
        let rowHeight: CGFloat
        let visibleRows: Int
        let size: CGSize
        let scrollable: Bool
        let showsFooter: Bool

        var isStacked: Bool { rowStyle == .stacked }
    }

    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodePalette) private var palette
    @ObservedObject var completion: ComposerCompletion
    let maxWidth: CGFloat
    var maxHeight: CGFloat? = nil
    let anchorX: () -> CGFloat?
    let onAccept: (Int) -> Void
    @ObservedObject private var typography = Typography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: .topLeading) {
                if !completion.rows.isEmpty {
                    // Read so a typography change redraws; fonts and colors are cached.
                    let _ = typography.snapshot
                    let style = CardStyle.current(ghostty.config, in: palette)
                    let layout = Self.layout(
                        completion.rows,
                        fonts: style.fonts,
                        maxWidth: maxWidth,
                        maxHeight: maxHeight)
                    // The card's text starts at its own inset; the list's text lines up with the word.
                    let x = Self.popupX(
                        anchorX: anchorX(), cardWidth: layout.size.width, maxWidth: maxWidth)
                    CompletionList(
                        rows: completion.rows.map { ($0.display, $0.meta) },
                        selected: completion.selected,
                        revision: completion.revision,
                        rowHeight: layout.rowHeight,
                        rowStyle: layout.rowStyle,
                        showsScrollIndicators: layout.scrollable,
                        showsFooter: layout.showsFooter,
                        onAccept: onAccept)
                        .frame(width: layout.size.width, height: layout.size.height)
                        .pcodeCardSurface(style)
                        // Not alignment guides: SwiftUI drops them on content inside
                        // an `if`, which hung the list down from the card's top-left.
                        .offset(x: x, y: -layout.size.height - CompletionLayer.margin)
                        .animation(CompletionLayer.resizeAnimation(reduceMotion: reduceMotion), value: layout.size)
                        .animation(CompletionLayer.resizeAnimation(reduceMotion: reduceMotion), value: x)
                        .transition(CompletionPopupTransition(
                            anchor: CompletionLayer.anchor(
                                CGPoint(x: x, y: -CompletionLayer.margin), in: layout.size),
                            upward: true,
                            reduceMotion: reduceMotion))
                }
            }
            .animation(
                CompletionLayer.visibilityAnimation(isOpen: !completion.rows.isEmpty, reduceMotion: reduceMotion),
                value: !completion.rows.isEmpty)
    }

    /// One dense inline row: a line of the card's body font and a little air.
    static func rowHeight(_ fonts: CardFonts) -> CGFloat {
        fonts.bodyLineHeight + 2 * CompletionLayer.rowPadding
    }

    /// One stacked row: name over description, with clear vertical separation between items.
    static func stackedRowHeight(_ fonts: CardFonts) -> CGFloat {
        fonts.bodyLineHeight + CompletionLayer.stackedLineSpacing + fonts.detailLineHeight
            + 2 * CompletionLayer.stackedRowPadding
    }

    /// Horizontal offset of the completion card inside its composer container, aligning
    /// row text with `anchorX` while staying clamped within `[0, maxWidth - cardWidth]`.
    static func popupX(anchorX: CGFloat?, cardWidth: CGFloat, maxWidth: CGFloat) -> CGFloat {
        let rawX = (anchorX ?? 0) - CompletionLayer.textInset - CompletionLayer.listPadding
        return min(max(0, rawX), max(0, maxWidth - cardWidth))
    }

    /// Adaptive layout for the native composer's completion card: inline two-column rows
    /// when descriptions have room to stay readable, switching to stacked name-over-
    /// description rows when a narrow card or large font would squeeze descriptions short.
    static func layout(
        _ rows: [ComposerCompletion.Row],
        fonts: CardFonts,
        maxWidth: CGFloat,
        maxHeight: CGFloat? = nil
    ) -> Layout {
        guard !rows.isEmpty else {
            return Layout(
                rowStyle: .inline(textWidth: 0),
                rowHeight: rowHeight(fonts),
                visibleRows: 0,
                size: .zero,
                scrollable: false,
                showsFooter: false)
        }

        let texts = rows.map(\.display)
        let metas = rows.map(\.meta)
        let hasMeta = metas.contains { !$0.isEmpty }
        let naturalTextWidth = CompletionLayer.textWidth(texts, fonts: fonts)
        let naturalInlineWidth = CompletionLayer.width(texts: texts, metas: metas, fonts: fonts)
        let inlineCardWidth = maxWidth > 0 ? min(naturalInlineWidth, maxWidth) : naturalInlineWidth

        let stacked: Bool
        if hasMeta, maxWidth > 0 {
            let horizontalInset = 2 * (CompletionLayer.textInset + CompletionLayer.listPadding)
            let innerWidth = max(0, inlineCardWidth - horizontalInset)
            let availableMetaWidth = innerWidth - naturalTextWidth - CompletionLayer.columnGap
            let metaColumns = CompletionLayer.columns(metas, max: CompletionLayer.maxMetaColumns)
            let naturalMetaWidth = ceil(metaColumns * fonts.detailAdvance)
            let minUsefulMetaWidth = ceil(CGFloat(CompletionLayer.minInlineMetaColumns) * fonts.detailAdvance)
            let requiredMetaWidth = min(naturalMetaWidth, minUsefulMetaWidth)
            stacked = availableMetaWidth < requiredMetaWidth
        } else {
            stacked = false
        }

        let rowStyle: CompletionList.RowStyle
        let cardWidth: CGFloat
        let heightPerRow: CGFloat
        let rowCap: Int

        if stacked {
            rowStyle = .stacked
            let naturalStackedWidth = CompletionLayer.stackedWidth(texts: texts, metas: metas, fonts: fonts)
            cardWidth = maxWidth > 0 ? min(naturalStackedWidth, maxWidth) : naturalStackedWidth
            heightPerRow = stackedRowHeight(fonts)
            rowCap = CompletionLayer.maxStackedRows
        } else {
            rowStyle = .inline(textWidth: naturalTextWidth)
            cardWidth = inlineCardWidth
            heightPerRow = rowHeight(fonts)
            rowCap = CompletionLayer.maxRows
        }

        let footerHeight = CompletionLayer.footerHeight(fonts: fonts)
        let showsFooter = maxHeight.map { $0 >= heightPerRow + 2 * CompletionLayer.listPadding + footerHeight } ?? true
        let verticalChrome = 2 * CompletionLayer.listPadding + (showsFooter ? footerHeight : 0)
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
            scrollable: scrollable,
            showsFooter: showsFooter)
    }
}

/// Offers a new draft its own worktree while another session is working in the same checkout,
/// where each would be editing under the other.
private struct WorktreeOffer: View {
    let workspace: Workspace
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    let verticalPadding: CGFloat
    @State private var checkoutIsBusy = false

    /// Waits for the host to say where it runs: `worktree` may already have given it one.
    private var isEligible: Bool {
        session.isOpenToWorktree && pane.sessionContext.isWorktree == false
    }

    var body: some View {
        VStack(spacing: 0) {
            if isEligible, checkoutIsBusy {
                ComposerNotice(
                    title: "Another session is working in this folder",
                    detail: "Give this one its own worktree so their edits don't collide. "
                        + "Uncommitted changes stay behind in this folder.",
                    isError: false,
                    actions: [
                        ("New Worktree", { session.worktreeChoice = .new }),
                        ("Stay Here", { session.declinedWorktree = true }),
                    ])
                    .padding(.vertical, verticalPadding)
            }
        }
        .task(id: isEligible) {
            while isEligible, !Task.isCancelled {
                let isWorking = workspace.sessions(sharing: pane.workDirectory).isWorking
                if isWorking != checkoutIsBusy { checkoutIsBusy = isWorking }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

/// A card above the composer for a startup state, with optional buttons.
private struct ComposerNotice: View {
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
