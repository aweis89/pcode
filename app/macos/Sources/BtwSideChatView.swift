import AppKit
import SwiftUI

// MARK: - Adaptive layout geometry

/// Sizing rules for the native `/btw` side chat, shared by the docked Conductor. Where the pane
/// is wide enough it is a panel beside the conversation, with the same edges, gap and outline
/// as the Inspector; on narrower panes it floats over the conversation as an inset card.
enum BtwSideChatLayout {
    static let splitThreshold: CGFloat = 820
    static let minMainWidth: CGFloat = 440
    static let minCardWidth: CGFloat = 340
    static let defaultFraction: CGFloat = 0.42
    /// The card can always be dragged this wide, even where that leaves less than `minMainWidth`.
    static let guaranteedFraction: CGFloat = 0.50
    static let maxFraction: CGFloat = 0.80
    /// Space around the card while it floats.
    static let floatingInset: CGFloat = 12
    /// The gap a docked panel keeps from the conversation, as the Inspector's.
    static let splitGap = ChromeStyle.panelChannelWidth
    static let resizeStripWidth: CGFloat = 10

    /// Space between the card and the pane's top, bottom and trailing edges: none when docked,
    /// so it lines up with the conversation's panel.
    static func insets(floats: Bool) -> EdgeInsets {
        let inset = floats ? floatingInset : 0
        return EdgeInsets(top: inset, leading: 0, bottom: inset, trailing: inset)
    }

    /// Where the resize strip goes from the card's leading edge: centered on the edge of a
    /// floating card, and in the gap beside a docked one.
    static func resizeStripOffset(floats: Bool) -> CGFloat {
        -resizeStripWidth / 2 - (floats ? 0 : splitGap / 2)
    }

    static func shouldUseOverlay(totalWidth: CGFloat) -> Bool {
        totalWidth < splitThreshold
    }

    static func cardWidth(
        in totalWidth: CGFloat,
        fraction: CGFloat,
        isOverlay: Bool,
        inspectorWidth: CGFloat? = nil
    ) -> CGFloat {
        // Stand in for the open right-hand inspector, edge for edge.
        if let inspectorWidth { return inspectorWidth }
        let usable = max(200, totalWidth - 2 * floatingInset)
        let floor = min(usable, minCardWidth)
        var ceiling = totalWidth * maxFraction
        if !isOverlay {
            let besideMain = totalWidth - minMainWidth - splitGap
            ceiling = min(ceiling, max(besideMain, totalWidth * guaranteedFraction))
        }
        return min(max(floor, ceiling), max(floor, totalWidth * fraction))
    }

    /// Width reserved beside the main conversation in side-by-side mode.
    static func reservedSplitWidth(cardWidth: CGFloat) -> CGFloat {
        cardWidth + splitGap
    }

    /// Clamp a dragged width fraction to the card's actual rendered `[min, max]` bounds so
    /// dragging past the widest it can be never creates a dead zone.
    static func clampedDragFraction(
        proposed: CGFloat,
        in totalWidth: CGFloat,
        isOverlay: Bool
    ) -> CGFloat {
        guard totalWidth > 0 else { return defaultFraction }
        let renderedWidth = cardWidth(in: totalWidth, fraction: proposed, isOverlay: isOverlay)
        return min(maxFraction, max(0.1, renderedWidth / totalWidth))
    }

    /// Maximum height for the `/btw` completion menu above its mini-composer input so it
    /// stays below the card header and inside the clipped card frame.
    static func completionMaxHeight(transcriptHeight: CGFloat) -> CGFloat {
        // The input sits at least 6pt below the transcript (plus any banners and the thread's
        // actions); leaving `margin` above
        // the input guarantees at least 6pt clearance under the header divider.
        max(0, floor(transcriptHeight - CompletionLayer.margin))
    }
}

// MARK: - Side chat card

/// Integrated native `/btw` side chat card for workspace session panes:
/// a panel on the right (`SideCard`) with native thread switching,
/// live transcript streaming, one-click summarize/merge, and a composer of its own
/// (`BtwInput`, the main composer's editor).
struct BtwSideChatCard: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var session: ComposerSession
    @ObservedObject var drawer: Drawer
    @ObservedObject var model: BtwThreadModel
    /// The side chat's composer: its editor, draft and model pick (`session.btwInput`).
    @ObservedObject var input: BtwInput
    @ObservedObject private var typography = Typography.shared
    @ObservedObject private var dictation = Dictation.shared
    @ObservedObject private var speechPrefs = SpeechPreferences.shared
    @AppStorage(ComposerStyle.key) private var composerStyle = ComposerStyle.classic
    /// Drawn as a card over other content, rather than as a panel beside the conversation.
    let floats: Bool
    let totalWidth: CGFloat
    let cardWidth: CGFloat
    /// When `/btw` occupies an open split inspector column, dragging its left edge resizes that split.
    var onResizeInspector: ((CGFloat) -> Void)? = nil
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    /// Zero until the editor reports: the style's minimum height stands in.
    @State private var inputHeight: CGFloat = 0
    @State private var inputFocused = false
    @State private var showThreadPicker = false
    @State private var dragStart: CGFloat?
    @State private var filePicker: TerminalPicker?
    @State private var modelPicker: TerminalPicker?
    @State private var effortPopoverShown = false
    /// When each pill's popover last closed from a click outside: that click, landing on
    /// its own pill, must not open it again (as the main composer's `justDismissed`).
    @State private var popoverDismissedAt: [String: Date] = [:]
    /// Measured height of the transcript region between the header divider and mini-composer,
    /// so the completion menu never covers the header or clips against the card frame.
    @State private var transcriptHeight: CGFloat = 0

    private var isDark: Bool {
        !NSColor(surfaceColors.background).isLightColor
    }

    private var colorScheme: ColorScheme { isDark ? .dark : .light }
    private var foreground: Color { surfaceColors.foreground }
    private var muted: Color { foreground.opacity(PickTheme.mutedOpacity) }

    /// Shared by the card chrome and the transcript scroll view so there is no seam.
    private var cardSurfaceNSColor: NSColor {
        SideCard.surface(over: NSColor(surfaceColors.background), floats: floats)
    }

    private var cardSurface: Color {
        Color(nsColor: cardSurfaceNSColor)
    }

    private var theme: TranscriptTheme {
        TranscriptTheme.make(
            background: cardSurfaceNSColor,
            foreground: NSColor(surfaceColors.foreground)
        )
        .withAccent(Self.accent)
    }

    /// As wide as the main composer would be here, so it keeps to the transcript's column
    /// in a wide panel.
    private var composerWidth: CGFloat {
        min(max(0, cardWidth - 2 * NativeSessionPaneContent.horizontalPadding),
            NativeSessionPaneContent.cardWidth(for: typography.snapshot))
    }

    private var asides: [AsideState] { model.asides }
    private var summaries: [AsideThreadSummary] { model.store.threadSummaries }
    private var currentSummary: AsideThreadSummary? {
        summaries.first(where: { $0.id == model.thread })
    }
    private var activeIndex: Int? {
        summaries.firstIndex(where: { $0.id == model.thread })
    }
    private var isThreadRunning: Bool {
        asides.last?.isRunning ?? false
    }
    private var hasSettledAnswer: Bool {
        asides.contains { !$0.isRunning && !$0.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    private var bridgedStatus: String {
        asides.reversed().first(where: { !$0.bridged.isEmpty })?.bridged ?? ""
    }
    /// "Not running" is wrong while the session's host starts, and until this side chat's
    /// own connection tries again once it has.
    private var isHostComingUp: Bool {
        (session.connection == .starting || session.connection == .attached)
            && model.note == AsideObserver.notRunningMessage(model.host)
    }
    /// No thread yet: what this side chat sends starts one.
    private var isNewThread: Bool { model.thread == ComposerSession.newBtwThread }
    /// The model the next question goes to without a pick: the thread's, else the conversation's.
    private var inheritedModel: String {
        if let threadModel = asides.last?.model, !threadModel.isEmpty { return threadModel }
        return session.state.model
    }
    private var effectiveModel: String { input.targetModel ?? inheritedModel }
    /// The conversation's effort, or nil when its model has no effort control.
    private var sessionEffort: String? { SessionMetadataDisplay.normalizedEffort(session.state.effort) }
    /// The effort the next question asks at without an effort pick, as the host reads it
    /// (`follow_up_target`): a picked model alone runs at its own default (the
    /// conversation's model at the conversation's effort), else the thread's effort.
    private var inheritedEffort: String {
        if let targetModel = input.targetModel {
            return targetModel == session.state.model ? sessionEffort ?? "default" : "default"
        }
        if let last = asides.last {
            if !last.effort.isEmpty { return last.effort }
            if !last.model.isEmpty { return "default" }
        }
        return sessionEffort ?? "default"
    }
    private var effectiveEffort: String { input.targetEffort ?? inheritedEffort }
    /// Hidden for the conversation's model when it has no effort control, as in the main composer.
    private var showsEffortPill: Bool {
        effectiveModel != session.state.model || sessionEffort != nil
    }

    var body: some View {
        let liveFonts = PickFonts(typography: typography.snapshot)

        VStack(spacing: 0) {
            header(fonts: liveFonts)

            SideCardDivider(isDark: isDark)

            ZStack {
                BtwTranscriptRepresentable(
                    asides: asides,
                    docked: false,
                    theme: theme,
                    typography: typography,
                    swallowsQToReturnFocus: false,
                    handlesCtrlQ: true,
                    onFocusTerminal: { input.focus() },
                    onClose: { input.dismiss() },
                    onNextThread: { _ = session.nextBtwThread() },
                    onInspectFile: onInspectFile,
                    onMake: { drawer.contentView = $0 }
                )
                .overlay(alignment: .bottom) {
                    // Scrolled lines melt into the controls under them, as in the main pane.
                    LinearGradient(
                        colors: [cardSurface.opacity(0), cardSurface], startPoint: .top, endPoint: .bottom)
                        .frame(height: 14)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .bottom) {
                    let pending = asides.last(where: \.isRunning)?.pendingPrompts ?? []
                    PendingPromptsOverlay(prompts: pending, theme: theme, typography: typography)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                        .animation(Motion.disclosure(reduceMotion: reduceMotion), value: pending)
                }
                if isNewThread && asides.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(Color.pcodeSideThread)
                            .padding(.bottom, 2)
                        Text("Ask a side question")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(foreground.opacity(0.85))
                        Text("It runs beside the conversation without interrupting it.")
                            .font(.system(size: 11))
                            .foregroundStyle(muted)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 16)
                    .allowsHitTesting(false)
                } else if asides.isEmpty && model.note.isEmpty {
                    VStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Starting side question…")
                            .foregroundStyle(muted)
                            .font(.system(size: 12))
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { transcriptHeight = $0 }
            .zIndex(0)

            if !model.note.isEmpty, !isHostComingUp {
                noteBanner(model.note, isError: false)
                    .zIndex(0)
            }
            if let error = session.btwError, !error.isEmpty {
                noteBanner(error, isError: true)
                    .zIndex(0)
            }

            if !isNewThread {
                threadActions
                    .frame(width: composerWidth)
                    .zIndex(0)
            }
            if !input.quotes.isEmpty {
                ComposerQuoteList(quotes: input.quotes, accent: Color(nsColor: Self.accent)) { quote in
                    input.quotes.removeAll { $0.id == quote.id }
                    input.focus()
                }
                .frame(width: composerWidth)
                .padding(.top, 6)
                .zIndex(0)
            }
            composer
                .zIndex(1)
        }
        .modifier(SideCardChrome(surface: cardSurface, isDark: isDark, floats: floats))
        .overlay(alignment: .leading) {
            resizeStrip
        }
        .environment(\.colorScheme, colorScheme)
        .onChange(of: model.thread) {
            // A pick still open would apply to a thread it wasn't opened for.
            filePicker?.cancel()
            modelPicker?.cancel()
            effortPopoverShown = false
        }
        .onChange(of: inputFocused) { _, focused in
            if !focused { session.btwCompletion.close() }
        }
        .onChange(of: filePicker != nil || modelPicker != nil || effortPopoverShown || showThreadPicker) { _, open in
            session.btwPopoverOpen = open
        }
        .onDisappear {
            filePicker?.cancel()
            modelPicker?.cancel()
            if drawer.thread === model || !drawer.visible {
                session.btwPopoverOpen = false
                session.btwCompletion.close()
            }
        }
    }

    // MARK: Header & native thread switcher

    private func header(fonts: PickFonts) -> some View {
        HStack(spacing: 6) {
            // The status strip pill's symbol, so the card reads as what that pill opened.
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.pcodeSideThread)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.pcodeSideThread.opacity(isDark ? 0.18 : 0.11))
                )
                .accessibilityLabel("Side thread")

            threadSwitcherButton

            Spacer(minLength: 4)

            newThreadButton

            actionsMenu

            BtwCloseButton(color: foreground) {
                input.dismiss()
            }
        }
        .modifier(SideCardHeaderFrame())
    }

    private var threadSwitcherButton: some View {
        let first = asides.first
        let title = first.map { BtwDrawerContent.excerpt($0.question) }
            ?? (isNewThread ? "New side thread" : "Side thread")
        // A new thread beside existing ones can switch back to any of them.
        let multi = summaries.count > 1 || (isNewThread && !summaries.isEmpty)
        let unreadElsewhere = summaries.contains { $0.id != model.thread && $0.hasUnread }

        return BtwHeaderPill(foreground: foreground, isDark: isDark, interactive: multi) {
            if !summaries.isEmpty {
                session.btwCompletion.close()
                showThreadPicker.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if multi, let idx = activeIndex {
                    HStack(spacing: 3) {
                        if unreadElsewhere {
                            Circle()
                                .fill(Color.pcodeSideThread)
                                .frame(width: 5, height: 5)
                        }
                        Text("\(idx + 1)/\(summaries.count)")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(muted)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(muted)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(foreground.opacity(isDark ? 0.08 : 0.06))
                    )
                    .fixedSize()
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .help(multi ? "Switch side thread (⌃\\)" : title)
        .floatingCard(isPresented: $showThreadPicker, edge: .below) {
            BtwThreadPickerPopover(
                summaries: summaries,
                activeThreadID: model.thread,
                onSelect: { id in
                    showThreadPicker = false
                    session.selectBtwThread(id)
                    input.focus()
                }
            )
        }
    }

    /// One click to a fresh side thread; the existing ones stay in the switcher.
    private var newThreadButton: some View {
        // `startNewBtwThread` closes completions and focuses the input itself.
        SideCardIconButton(systemImage: "plus.bubble", color: foreground, help: "New side thread") {
            session.startNewBtwThread()
        }
        .disabled(isNewThread)
        .opacity(isNewThread ? 0.4 : 1)
    }

    private var actionsMenu: some View {
        Menu {
            Button {
                session.keepBtwThread(model.thread, action: "summary")
            } label: {
                Label("Summarize into chat", systemImage: "text.quote")
            }
            .disabled(!hasSettledAnswer || isThreadRunning)

            Button {
                session.keepBtwThread(model.thread, action: "merge")
            } label: {
                Label("Merge into chat", systemImage: "arrow.triangle.merge")
            }
            .disabled(!hasSettledAnswer || isThreadRunning)

            Divider()

            Button {
                session.referenceBtwInNewSession(model.thread)
            } label: {
                Label("Reference in new session", systemImage: "square.and.pencil")
            }
            .disabled(ComposerSession.btwReference(to: asides) == nil)

            Button {
                session.copyBtwAnswer(model.thread)
            } label: {
                Label("Copy latest answer", systemImage: "doc.on.doc")
            }
            .disabled(!hasSettledAnswer)

            if isThreadRunning {
                Divider()
                Button(role: .destructive) {
                    session.cancelBtw()
                } label: {
                    Label("Stop running", systemImage: "stop.circle")
                }
            }
        } label: {
            SideCardIcon(systemImage: "ellipsis", color: foreground)
        }
        .pcodeTitleBarLabelMenuStyle()
        .fixedSize()
        .help("Thread actions")
    }

    // MARK: Composer

    /// The side chat's own accent, where the main composer uses the theme's: the same
    /// editor, with the color saying which conversation it sends to.
    private static var accent: NSColor { .pcodeSideThread }
    private static let maxInputHeight: CGFloat = 160

    /// Composer controls follow a large reading font up a little, as the main composer's.
    private var controlScale: CGFloat {
        ComposerToolbarLayout.controlScale(typographySize: typography.snapshot.size)
    }

    private var placeholder: String {
        if isNewThread { return "Ask a side question… @ for files" }
        return isThreadRunning
            ? input.sendMode.placeholder(offering: input.sendModes) : "Reply in side thread…"
    }

    private var composer: some View {
        let dictating = dictation.isActive(for: input)
        // The row holds only the model and effort, so it always has room for the buttons.
        let placement = ComposerPlacement(style: composerStyle, scale: controlScale, buttonsFit: true)
        return ComposerFrame(
            placement: placement,
            surface: ComposerSurface(
                style: composerStyle, theme: theme, background: cardSurfaceNSColor,
                focused: inputFocused),
            dictation: dictating ? dictation : nil, dictationAccent: Self.accent,
            onStop: isThreadRunning ? { session.cancelBtw() } : nil
        ) {
            composerPills
            Spacer(minLength: 0)
            if isThreadRunning {
                StripStopButton(help: "Stop side answer (/stop)") { session.cancelBtw() }
            }
        } leading: {
            fileButton
        } trailing: {
            trailingControls
        } editor: {
            ComposerEditorRow(
                placement: placement, height: .measured(min(inputHeight, Self.maxInputHeight)),
                dictating: dictating, onTap: { input.focus() }
            ) {
                fileButton
            } trailing: {
                trailingControls
            } editor: {
                ComposerEditor(
                    editor: input.editor,
                    foreground: NSColor(foreground),
                    accent: Self.accent,
                    contentHeight: $inputHeight,
                    isFocused: $inputFocused,
                    placeholder: placeholder,
                    verticalInset: composerStyle.verticalInset)
            }
            .overlay(alignment: .topLeading) {
                ComposerCompletionLayer(
                    completion: session.btwCompletion,
                    maxWidth: composerWidth,
                    maxHeight: transcriptHeight > 0
                        ? BtwSideChatLayout.completionMaxHeight(transcriptHeight: transcriptHeight)
                        : nil,
                    anchorX: { completionAnchorX() },
                    onAccept: { index in
                        if let row = session.btwCompletion.row(index), let textView = input.textView {
                            session.btwCompletion.take(row, into: textView)
                        }
                        input.focus()
                    }
                )
            }
        }
        .animation(Motion.micro(reduceMotion: reduceMotion), value: inputFocused)
        .frame(width: composerWidth)
        .padding(.top, 6)
        .padding(.bottom, composerStyle.trayBottomPadding)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Side thread composer")
        .onAppear {
            if drawer.consumePendingInputFocus() { input.focus() }
        }
        .onChange(of: input.filePickerToken) { openFilePicker() }
        .onChange(of: drawer.focusInputGeneration) {
            _ = drawer.consumePendingInputFocus()
            input.focus()
        }
    }

    private func completionAnchorX() -> CGFloat? {
        guard let row = session.btwCompletion.rows.first else { return nil }
        return input.textView?.characterOrigin(at: row.range.location)?.x
    }

    private var trailingControls: some View {
        HStack(spacing: 5) {
            if speechPrefs.enabled, Dictation.isSupported {
                DictationMicButton(session: input, scale: controlScale)
            }
            sendButton
        }
    }

    private var sendButton: some View {
        ModeSendButton(
            canSend: input.hasDraft,
            mode: isThreadRunning ? input.sendMode : nil,
            ignoresMode: input.isCommand,
            modes: input.sendModes,
            accent: Self.accent, scale: controlScale,
            onSelect: { input.sendMode = $0 },
            onSend: { input.submit() })
    }

    // MARK: File, model and effort pills

    /// Names a file in the side chat's input.
    private var fileButton: some View {
        Button { openFilePicker() } label: {
            Image(systemName: "at")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary).frame(width: 22, height: 24)
                .contentShape(Rectangle())
        }
        .modifier(ComposerControl())
        .layoutPriority(1)
        .help(ShortcutStore.shared.help("Insert a file reference", .insertFile))
        .accessibilityLabel("Insert file")
        .pickerPopover(filePicker, dismiss: { dismissPopover("file") { filePicker?.cancel() } }) { picker in
            NativePickerView(
                picker: picker, title: "Insert File", icon: "at", shortcut: nil,
                placeholder: "Search files", rowText: NativePickerView.fileText)
                .frame(width: 380)
        }
    }

    /// The side chat's model and effort, which go along with what it sends next.
    private var composerPills: some View {
        let modelParts = SessionMetadataDisplay.splitModel(effectiveModel)
        return HStack(spacing: 2) {
            if !modelParts.name.isEmpty {
                Button { openModelPicker() } label: {
                    ComposerModelPillLabel(
                        display: ComposerModelPillDisplay(
                            // On a narrow card it would only be a letter or two; the tooltip has it.
                            provider: cardWidth >= 420 ? modelParts.provider : nil,
                            model: NativeSessionPaneContent.modelLabel(modelParts.name),
                            isTeam: false, worker: nil),
                        isFallback: false, showsChevron: true, isDark: isDark, aboveEditor: true,
                        activity: isThreadRunning ? .responding : nil,
                        logoProvider: modelParts.provider,
                        logoModel: modelParts.name)
                }
                .modifier(ComposerControl())
                .help("Model for this side thread — \(effectiveModel)")
                .pickerPopover(modelPicker, dismiss: { dismissPopover("model") { modelPicker?.cancel() } }) { picker in
                    NativePickerView(
                        picker: picker, title: "Side Model", icon: "cpu", shortcut: nil,
                        placeholder: "Search, or provider:model-id", showsNote: false,
                        rowText: NativePickerView.modelText)
                        .frame(width: 300)
                }
            }

            if showsEffortPill {
                Button {
                    if !justDismissed("effort") {
                        session.btwCompletion.close()
                        effortPopoverShown.toggle()
                    }
                } label: {
                    EffortPillLabel(effort: effectiveEffort).fixedSize()
                }
                .modifier(ComposerControl())
                .layoutPriority(1)
                .help("Thinking effort for this side thread: \(effectiveEffort)")
                .floatingCard(
                    isPresented: Binding(
                        get: { effortPopoverShown },
                        set: { shown in
                            if !shown, effortPopoverShown { dismissPopover("effort") { effortPopoverShown = false } }
                        })
                ) {
                    EffortPopover(activeEffort: effectiveEffort, shortcut: nil) { level in
                        effortPopoverShown = false
                        // What would run anyway sends nothing, so the thread keeps its session.
                        input.targetEffort = level == inheritedEffort ? nil : level
                        input.focus()
                    }
                }
            }
        }
    }

    /// A popover closed by a click outside it: noted, so that click doesn't reopen it.
    private func dismissPopover(_ pill: String, close: () -> Void) {
        popoverDismissedAt[pill] = Date()
        close()
    }

    private func justDismissed(_ pill: String) -> Bool {
        Date().timeIntervalSince(popoverDismissedAt[pill] ?? .distantPast) < 0.3
    }

    /// The workspace's files, as the main composer's picker lists them; the pick is
    /// named at the side chat input's caret.
    private func openFilePicker() {
        if let open = filePicker {
            open.cancel()
            return
        }
        guard !justDismissed("file") else { return }
        guard let files = session.completion.files else { return }
        session.btwCompletion.close()
        let picker = TerminalPicker()
        picker.onClosed = { [weak picker] in
            if let picker, filePicker === picker { filePicker = nil }
        }
        picker.showLocal(ComposerSession.filePickerList(files.paths, loaded: files.isLoaded)) { id, _ in
            guard let id, let textView = input.textView else { return }
            ComposerSession.insertReference(FileIndex.Item(path: id), into: textView)
            session.btwCompletion.close()
            DispatchQueue.main.async { input.focus() }
        }
        guard picker.payload != nil else { return }
        filePicker = picker
    }

    /// The session's model list; the pick goes along with this side chat's next question.
    private func openModelPicker() {
        if let open = modelPicker {
            open.cancel()
            return
        }
        guard !justDismissed("model") else { return }
        session.btwCompletion.close()
        let choices = session.cachedModelChoices().filter { !$0.hasPrefix("team:") }
        let picker = TerminalPicker(preferModelsFrom: effectiveModel)
        picker.onClosed = { [weak picker] in
            if let picker, modelPicker === picker { modelPicker = nil }
        }
        let list = NativeCommands.modelList(
            choices,
            providers: NativeCommands.modelProviders(choices, includeTeams: false),
            current: effectiveModel)
        picker.showLocal(list) { id, _ in
            let choice = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !choice.isEmpty else { return }
            // Only `provider:model` reaches the host as a target (`btwTargetWord`).
            guard ComposerSession.btwTargetWord(model: choice, effort: nil) != nil else {
                session.btwError = choice.hasPrefix("team:")
                    ? "\(choice) is a model team and can't be used in /btw; pick a single model."
                    : "Pick a model as provider:model (\(choice) names no provider)."
                return
            }
            // What would run anyway sends nothing, so the thread keeps its session.
            input.targetModel = choice == inheritedModel ? nil : choice
            DispatchQueue.main.async { input.focus() }
        }
        guard picker.payload != nil else { return }
        modelPicker = picker
    }

    /// What can be done with the thread's answer. Always there for a thread, only dimmed
    /// until it has an answer: appearing would push the answer being read up.
    private var threadActions: some View {
        HStack(spacing: 2) {
            Group {
                BtwQuickActionButton(icon: "text.quote", title: "Summarize", foreground: foreground) {
                    session.keepBtwThread(model.thread, action: "summary")
                }
                .help("Send a summary of this thread to the main chat (/summarize)")

                BtwQuickActionButton(icon: "arrow.triangle.merge", title: "Merge", foreground: foreground) {
                    session.keepBtwThread(model.thread, action: "merge")
                }
                .help("Merge this thread into the main conversation (/merge)")
            }
            .disabled(!hasSettledAnswer || isThreadRunning)

            Spacer(minLength: 4)

            if !bridgedStatus.isEmpty {
                Label(bridgedStatus.capitalized, systemImage: "checkmark")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(muted)
            }
        }
        // The icons start where the transcript's text above them does.
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private func noteBanner(_ text: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.circle" : "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(isError ? Color.red.opacity(0.9) : muted)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(isError ? Color.red.opacity(0.92) : muted)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SideCard.contentInset)
        .padding(.vertical, 5)
        .background(isError ? Color.red.opacity(isDark ? 0.12 : 0.08) : Color.clear)
    }

    // MARK: Resize handle

    private func resize(to fraction: CGFloat) {
        if let onResizeInspector {
            onResizeInspector(fraction)
        } else {
            drawer.sideChatFraction = BtwSideChatLayout.clampedDragFraction(
                proposed: fraction, in: totalWidth, isOverlay: floats)
        }
    }

    private var resizeStrip: some View {
        ResizeStrip(dragging: dragStart != nil)
            .frame(width: BtwSideChatLayout.resizeStripWidth)
            .modifier(DividerControls(
                label: "Side thread divider", size: cardWidth, growth: .left,
                action: { resize(to: BtwSideChatLayout.defaultFraction) },
                resize: { resize(to: $0 / max(1, totalWidth)) }
            ))
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { gesture in
                        guard totalWidth > 0 else { return }
                        let start = dragStart ?? (cardWidth / totalWidth)
                        dragStart = start
                        resize(to: start - gesture.translation.width / totalWidth)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .offset(x: BtwSideChatLayout.resizeStripOffset(floats: floats))
    }
}

// MARK: - Thread picker popover

private struct BtwThreadPickerPopover: View {
    let summaries: [AsideThreadSummary]
    let activeThreadID: String
    let onSelect: (String) -> Void

    @State private var focused: Int?
    @Namespace private var highlightNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(icon: "bubble.left.and.bubble.right", title: "Side Threads", shortcut: "⌃\\") {
                CardBadge(text: "\(summaries.count)")
            }
            CardDivider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(summaries.enumerated()), id: \.element.id) { index, summary in
                            row(summary, index: index).id(index)
                        }
                    }
                    .animation(Motion.selectionGlide(reduceMotion: reduceMotion), value: focused)
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: focused) { _, index in
                    if let index { proxy.scrollTo(index) }
                }
            }
        }
        .padding(FloatingCard.padding)
        .frame(width: 320)
        .cardMenuKeyboard(
            count: summaries.count,
            focused: $focused,
            start: summaries.firstIndex { $0.id == activeThreadID },
            onAccept: { index in
                guard summaries.indices.contains(index) else { return }
                onSelect(summaries[index].id)
            })
    }

    private func row(_ summary: AsideThreadSummary, index: Int) -> some View {
        let active = summary.id == activeThreadID
        let subtitle = subtitleText(summary)

        return Button {
            onSelect(summary.id)
        } label: {
            CardRow(highlighted: focused == index, namespace: highlightNamespace) {
                HStack(alignment: .top, spacing: 8) {
                    statusBadge(summary, active: active)
                        .frame(width: 14, height: 16)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(BtwDrawerContent.excerpt(summary.first.question))
                            .cardFont(.body, weight: .medium)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .cardFont(.detail)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    // The thread on show: the same checkmark as every card's current value.
                    CardCheckmark()
                        .opacity(active ? 1 : 0)
                        .padding(.top, 2)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { focused = index } else if focused == index { focused = nil }
        }
        .accessibilityLabel(subtitle.isEmpty
            ? BtwDrawerContent.excerpt(summary.first.question)
            : "\(BtwDrawerContent.excerpt(summary.first.question)), \(subtitle)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private func statusBadge(_ summary: AsideThreadSummary, active: Bool) -> some View {
        if summary.isRunning {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
        } else if summary.hasUnread {
            Circle()
                .fill(Color.pcodeSideThread)
                .frame(width: 7, height: 7)
        } else if summary.latest.status == "failed" || summary.latest.status == "timed out" {
            Image(systemName: "exclamationmark.circle.fill")
                .cardFont(.detail)
                .foregroundStyle(.red.opacity(0.85))
        } else {
            Circle()
                .fill(.secondary.opacity(active ? 0.9 : 0.45))
                .frame(width: 5, height: 5)
        }
    }

    private func subtitleText(_ summary: AsideThreadSummary) -> String {
        var parts: [String] = []
        if !summary.first.label.isEmpty { parts.append(summary.first.label) }
        if summary.isRunning {
            parts.append("running")
        } else if summary.latest.status != "answered" {
            parts.append(summary.latest.status)
        }
        if summary.followUpCount > 0 {
            parts.append("\(summary.followUpCount) \(summary.followUpCount == 1 ? "reply" : "replies")")
        }
        if !summary.bridged.isEmpty {
            parts.append(summary.bridged)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Activity strip clickable /btw pill

/// Clickable `/btw` toggle pill in the composer's status strip, always beside the
/// Thinking toggle in interactive panes so the side chat is discoverable: quiet like
/// Thinking when idle, violet while open or a thread is running or ready.
struct BtwStripPill: View {
    let running: Int
    let ready: Int
    let threadCount: Int
    let isOpen: Bool
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.pcodeStripDensity) private var density

    /// The count worth keeping beside the symbol when the words don't fit.
    static func compactLabel(running: Int, ready: Int, threadCount: Int) -> String {
        if running > 0 { return "\(running)" }
        if ready > 0 { return "\(ready)" }
        return threadCount > 1 ? "\(threadCount)" : ""
    }

    static func label(running: Int, ready: Int, threadCount: Int) -> String {
        if running > 0 { return "Side · \(running) running" }
        if ready > 0 { return "Side · \(ready) ready" }
        return threadCount > 1 ? "Side · \(threadCount)" : "Side"
    }

    private var label: String {
        Self.label(running: running, ready: ready, threadCount: threadCount)
    }

    private var active: Bool { running > 0 || ready > 0 }

    private var foreground: Color {
        if isOpen { return .pcodeSideThread }
        if active { return Color.primary.opacity(0.85) }
        return Color.secondary.opacity(threadCount > 0 ? 1 : 0.7)
    }

    private var fill: Color {
        if isOpen { return Color.pcodeSideThread.opacity(hovered ? 0.22 : 0.16) }
        if hovered { return Color.primary.opacity(0.08) }
        return active ? Color.primary.opacity(0.06) : .clear
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(active ? Color.pcodeSideThread : foreground)
                let text = density.showsLabels
                    ? label : Self.compactLabel(running: running, ready: ready, threadCount: threadCount)
                if !text.isEmpty {
                    Text(text)
                        .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium).monospacedDigit())
                        .foregroundStyle(foreground)
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(fill))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help((isOpen ? "Hide side thread (⌃Q)" : "Open side thread (⌃Q)")
            + (density.showsLabels || !active ? "" : "\n\(label)"))
        .accessibilityLabel(isOpen ? "Hide side thread" : "Open side thread")
        .accessibilityValue(label)
    }
}

// MARK: - Subtle button styles

private struct BtwHeaderPill<Label: View>: View {
    let foreground: Color
    let isDark: Bool
    let interactive: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            label()
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            interactive && hovered
                                ? foreground.opacity(isDark ? 0.08 : 0.06)
                                : Color.clear
                        )
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct BtwQuickActionButton: View {
    let icon: String
    let title: String
    let foreground: Color
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(foreground.opacity(isEnabled ? 0.65 : 0.28))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .contentShape(Capsule())
        }
        .modifier(ComposerControl())
    }
}
