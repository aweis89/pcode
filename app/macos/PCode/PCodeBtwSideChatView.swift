import AppKit
import SwiftUI

// MARK: - Adaptive layout geometry

/// Sizing rules for the native `/btw` side chat, shared by the docked Conductor: sits side-by-side on the right
/// when the pane is wide enough (never blocking the main conversation), and
/// falls back to a Peek-style floating card on narrower panes.
enum PCodeBtwSideChatLayout {
    static let splitThreshold: CGFloat = 820
    static let minMainWidth: CGFloat = 440
    static let minCardWidth: CGFloat = 340
    static let defaultFraction: CGFloat = 0.42
    /// The card can always be dragged this wide, even where that leaves less than `minMainWidth`.
    static let guaranteedFraction: CGFloat = 0.50
    static let maxFraction: CGFloat = 0.80
    static let trailingInset: CGFloat = 12
    static let verticalTopInset: CGFloat = 10
    static let verticalBottomInset: CGFloat = 12
    static let splitGap: CGFloat = 6

    static func shouldUseOverlay(totalWidth: CGFloat) -> Bool {
        totalWidth < splitThreshold
    }

    static func cardWidth(
        in totalWidth: CGFloat,
        fraction: CGFloat,
        isOverlay: Bool,
        inspectorWidth: CGFloat? = nil
    ) -> CGFloat {
        let usable = max(200, totalWidth - trailingInset - 12)
        if let inspectorWidth {
            // Fit inside the open right-hand inspector column without crossing onto the main chat.
            let target = inspectorWidth - trailingInset - splitGap
            return min(usable, max(200, target))
        }
        let floor = min(usable, minCardWidth)
        var ceiling = totalWidth * maxFraction
        if !isOverlay {
            let besideMain = totalWidth - minMainWidth - trailingInset - splitGap
            ceiling = min(ceiling, max(besideMain, totalWidth * guaranteedFraction))
        }
        return min(max(floor, ceiling), max(floor, totalWidth * fraction))
    }

    /// Width reserved beside the main conversation in side-by-side mode.
    static func reservedSplitWidth(cardWidth: CGFloat) -> CGFloat {
        cardWidth + trailingInset + splitGap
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
        max(0, floor(transcriptHeight - PCodeCompletionLayer.margin))
    }
}

// MARK: - Side chat card

/// Integrated native `/btw` side chat card for workspace session panes:
/// Peek-inspired floating surface on the right with native thread switching,
/// live transcript streaming, one-click summarize/merge, and a composer of its own
/// (`PCodeBtwInput`, the main composer's editor).
struct PCodeBtwSideChatCard: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var drawer: PCodeDrawer
    @ObservedObject var model: PCodeBtwThreadModel
    /// The side chat's composer: its editor, draft and model pick (`session.btwInput`).
    @ObservedObject var input: PCodeBtwInput
    @ObservedObject private var typography = PCodeTypography.shared
    @ObservedObject private var dictation = PCodeDictation.shared
    @ObservedObject private var speechPrefs = PCodeSpeechPreferences.shared
    @AppStorage(PCodeComposerStyle.key) private var composerStyle = PCodeComposerStyle.classic
    let elevatedShadow: Bool
    let usesOverlayClamp: Bool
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
    @State private var filePicker: PCodePicker?
    @State private var modelPicker: PCodePicker?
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
    private var muted: Color { foreground.opacity(PCodePickTheme.mutedOpacity) }

    /// Surface slightly lifted from the main window background (like Peek / composer),
    /// shared by both the card chrome and the transcript scroll view so there is no seam.
    private var cardSurfaceNSColor: NSColor {
        let base = NSColor(surfaceColors.background)
        return base.blended(withFraction: isDark ? 0.04 : 0.02, of: isDark ? .white : .black) ?? base
    }

    private var cardSurface: Color {
        Color(nsColor: cardSurfaceNSColor)
    }

    private var theme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: cardSurfaceNSColor,
            foreground: NSColor(surfaceColors.foreground)
        )
        .withAccent(Self.accent)
    }

    private var cardBorder: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.12)
    }

    private var dividerColor: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    private var asides: [PCodeAsideState] { model.asides }
    private var summaries: [PCodeAsideThreadSummary] { model.store.threadSummaries }
    private var currentSummary: PCodeAsideThreadSummary? {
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
    /// No thread yet: what this side chat sends starts one.
    private var isNewThread: Bool { model.thread == PCodeComposerSession.newBtwThread }
    /// The model the next question goes to without a pick: the thread's, else the conversation's.
    private var inheritedModel: String {
        if let threadModel = asides.last?.model, !threadModel.isEmpty { return threadModel }
        return session.state.model
    }
    private var effectiveModel: String { input.targetModel ?? inheritedModel }
    /// The conversation's effort, or nil when its model has no effort control.
    private var sessionEffort: String? { PCodeSessionMetadataDisplay.normalizedEffort(session.state.effort) }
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
        let liveFonts = PCodePickFonts(typography: typography.snapshot)
        let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(spacing: 0) {
            header(fonts: liveFonts)

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            ZStack {
                PCodeBtwTranscriptRepresentable(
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
                .padding(.top, 4)
                .overlay(alignment: .bottom) {
                    let pending = asides.last(where: \.isRunning)?.pendingPrompts ?? []
                    PCodePendingPromptsOverlay(prompts: pending, theme: theme, typography: typography)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                        .animation(PCodeMotion.disclosure(reduceMotion: reduceMotion), value: pending)
                }
                if isNewThread && asides.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(muted)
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

            if !model.note.isEmpty {
                noteBanner(model.note, isError: false)
                    .zIndex(0)
            }
            if let error = session.btwError, !error.isEmpty {
                noteBanner(error, isError: true)
                    .zIndex(0)
            }

            if !isNewThread {
                threadActions
                    .zIndex(0)
            }
            composer
                .zIndex(1)
        }
        .background(cardSurface)
        .clipShape(cardShape)
        .overlay(
            cardShape
                .strokeBorder(cardBorder, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .background(
            cardShape
                .fill(cardSurface)
                .shadow(
                    color: Color.black.opacity(elevatedShadow ? (isDark ? 0.44 : 0.22) : (isDark ? 0.26 : 0.10)),
                    radius: elevatedShadow ? 22 : 12,
                    x: -2,
                    y: elevatedShadow ? 8 : 3
                )
        )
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

    private func header(fonts: PCodePickFonts) -> some View {
        HStack(spacing: 6) {
            // Subtle warm side badge
            Text("side")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.orange.opacity(isDark ? 0.18 : 0.13))
                )

            threadSwitcherButton

            Spacer(minLength: 4)

            newThreadButton

            actionsMenu

            PCodeBtwCloseButton(color: foreground, isDark: isDark) {
                input.dismiss()
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    private var threadSwitcherButton: some View {
        let first = asides.first
        let title = first.map { PCodeBtwDrawerContent.excerpt($0.question) }
            ?? (isNewThread ? "New side thread" : "Side thread")
        // A new thread beside existing ones can switch back to any of them.
        let multi = summaries.count > 1 || (isNewThread && !summaries.isEmpty)
        let unreadElsewhere = summaries.contains { $0.id != model.thread && $0.hasUnread }

        return PCodeBtwHeaderPill(foreground: foreground, isDark: isDark, interactive: multi) {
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
                                .fill(Color.orange)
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
            PCodeBtwThreadPickerPopover(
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
        PCodeBtwNewThreadButton(color: foreground, isDark: isDark) {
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
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(foreground.opacity(0.5))
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Thread actions")
    }

    // MARK: Composer

    /// The side chat's own accent, where the main composer uses the theme's: the same
    /// editor, with the color saying which conversation it sends to.
    private static let accent = NSColor.systemOrange
    private static let maxInputHeight: CGFloat = 160

    /// Composer controls follow a large reading font up a little, as the main composer's.
    private var controlScale: CGFloat {
        PCodeComposerToolbarLayout.controlScale(typographySize: typography.snapshot.size)
    }

    private var placeholder: String {
        if isNewThread { return "Ask a side question… @ for files" }
        return isThreadRunning
            ? sendMode.placeholder(offering: PCodeSendMode.sideModes) : "Reply in side thread…"
    }

    private var composer: some View {
        let dictating = dictation.isActive(for: input)
        // The row holds only the model and effort, so it always has room for the buttons.
        let placement = PCodeComposerPlacement(style: composerStyle, scale: controlScale, buttonsFit: true)
        return PCodeComposerFrame(
            placement: placement,
            surface: PCodeComposerSurface(
                style: composerStyle, theme: theme, background: cardSurfaceNSColor,
                focused: inputFocused),
            dictating: dictating
        ) {
            composerPills
            Spacer(minLength: 0)
            if isThreadRunning {
                PCodeStripStopButton(help: "Stop side answer (/stop)") { session.cancelBtw() }
            }
        } leading: {
            fileButton
        } trailing: {
            trailingControls
        } editor: {
            PCodeComposerEditorRow(
                placement: placement, height: .measured(min(inputHeight, Self.maxInputHeight)),
                dictation: dictating ? dictation : nil, accent: Self.accent, onTap: { input.focus() }
            ) {
                fileButton
            } trailing: {
                trailingControls
            } editor: {
                PCodeComposerEditor(
                    editor: input.editor,
                    foreground: NSColor(foreground),
                    accent: Self.accent,
                    contentHeight: $inputHeight,
                    isFocused: $inputFocused,
                    placeholder: placeholder,
                    verticalInset: composerStyle.verticalInset)
            }
            .overlay(alignment: .topLeading) {
                PCodeComposerCompletionLayer(
                    completion: session.btwCompletion,
                    maxWidth: max(0, cardWidth - 20),
                    maxHeight: transcriptHeight > 0
                        ? PCodeBtwSideChatLayout.completionMaxHeight(transcriptHeight: transcriptHeight)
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
        .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: inputFocused)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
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
            if speechPrefs.enabled, PCodeDictation.isSupported {
                PCodeDictationMicButton(session: input, scale: controlScale)
            }
            sendButton
        }
    }

    /// How the draft reaches a running answer. A model or effort pick can't join one, so it
    /// waits, as the host has it (`SideQuestions.follow_up`).
    private var sendMode: PCodeSendMode {
        let picks = PCodeComposerSession.btwTargetWord(model: input.targetModel, effort: input.targetEffort) != nil
        return picks ? .queue : input.sendMode
    }

    private var sendButton: some View {
        PCodeModeSendButton(
            canSend: input.hasDraft,
            mode: isThreadRunning ? sendMode : nil,
            ignoresMode: input.isCommand,
            modes: PCodeSendMode.sideModes,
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
        .modifier(PCodeComposerControl())
        .layoutPriority(1)
        .help(PCodeShortcutStore.shared.help("Insert a file reference", .insertFile))
        .accessibilityLabel("Insert file")
        .pickerPopover(filePicker, dismiss: { dismissPopover("file") { filePicker?.cancel() } }) { picker in
            PCodeNativePickerView(
                picker: picker, title: "Insert File", icon: "at", shortcut: nil,
                placeholder: "Search files", rowText: PCodeNativePickerView.fileText)
                .frame(width: 380)
        }
    }

    /// The side chat's model and effort, which go along with what it sends next.
    private var composerPills: some View {
        let modelParts = PCodeSessionMetadataDisplay.splitModel(effectiveModel)
        return HStack(spacing: 2) {
            if !modelParts.name.isEmpty {
                Button { openModelPicker() } label: {
                    PCodeComposerModelPillLabel(
                        display: PCodeComposerModelPillDisplay(
                            // On a narrow card it would only be a letter or two; the tooltip has it.
                            provider: cardWidth >= 420 ? modelParts.provider : nil,
                            model: PCodeNativeSessionPaneContent.modelLabel(modelParts.name),
                            isTeam: false, worker: nil),
                        isFallback: false, showsChevron: true, isDark: isDark, aboveEditor: true)
                }
                .modifier(PCodeComposerControl())
                .help("Model for this side thread — \(effectiveModel)")
                .pickerPopover(modelPicker, dismiss: { dismissPopover("model") { modelPicker?.cancel() } }) { picker in
                    PCodeNativePickerView(
                        picker: picker, title: "Side Model", icon: "cpu", shortcut: nil,
                        placeholder: "Search, or provider:model-id", showsNote: false,
                        rowText: PCodeNativePickerView.modelText)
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
                    PCodeEffortPillLabel(effort: effectiveEffort).fixedSize()
                }
                .modifier(PCodeComposerControl())
                .layoutPriority(1)
                .help("Thinking effort for this side thread: \(effectiveEffort)")
                .floatingCard(
                    isPresented: Binding(
                        get: { effortPopoverShown },
                        set: { shown in
                            if !shown, effortPopoverShown { dismissPopover("effort") { effortPopoverShown = false } }
                        })
                ) {
                    PCodeEffortPopover(activeEffort: effectiveEffort, shortcut: nil) { level in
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
        let picker = PCodePicker()
        picker.onClosed = { [weak picker] in
            if let picker, filePicker === picker { filePicker = nil }
        }
        picker.showLocal(PCodeComposerSession.filePickerList(files.paths, loaded: files.isLoaded)) { id, _ in
            guard let id, let textView = input.textView else { return }
            PCodeComposerSession.insertReference(PCodeFileIndex.Item(path: id), into: textView)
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
        let picker = PCodePicker(preferModelsFrom: effectiveModel)
        picker.onClosed = { [weak picker] in
            if let picker, modelPicker === picker { modelPicker = nil }
        }
        let list = PCodeNativeCommands.modelList(
            choices,
            providers: PCodeNativeCommands.modelProviders(choices, includeTeams: false),
            current: effectiveModel)
        picker.showLocal(list) { id, _ in
            let choice = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !choice.isEmpty else { return }
            // Only `provider:model` reaches the host as a target (`btwTargetWord`).
            guard PCodeComposerSession.btwTargetWord(model: choice, effort: nil) != nil else {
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
                PCodeBtwQuickActionButton(icon: "text.quote", title: "Summarize", foreground: foreground) {
                    session.keepBtwThread(model.thread, action: "summary")
                }
                .help("Send a summary of this thread to the main chat (/summarize)")

                PCodeBtwQuickActionButton(icon: "arrow.triangle.merge", title: "Merge", foreground: foreground) {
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
        .padding(.leading, 9)
        .padding(.trailing, 16)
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
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isError ? Color.red.opacity(isDark ? 0.12 : 0.08) : Color.clear)
    }

    // MARK: Resize handle

    private func resize(to fraction: CGFloat) {
        if let onResizeInspector {
            onResizeInspector(fraction)
        } else {
            drawer.sideChatFraction = PCodeBtwSideChatLayout.clampedDragFraction(
                proposed: fraction, in: totalWidth, isOverlay: usesOverlayClamp)
        }
    }

    private var resizeStrip: some View {
        // A thread sharing the inspector column is inset inside that column.
        let inset = onResizeInspector == nil ? 0 : PCodeBtwSideChatLayout.trailingInset + PCodeBtwSideChatLayout.splitGap
        return PCodeResizeStrip(dragging: dragStart != nil)
            .frame(width: 10)
            .modifier(PCodeDividerControls(
                label: "Side thread divider", size: cardWidth, growth: .left,
                action: { resize(to: PCodeBtwSideChatLayout.defaultFraction) },
                resize: { resize(to: ($0 + inset) / max(1, totalWidth)) }
            ))
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { gesture in
                        guard totalWidth > 0 else { return }
                        let start = dragStart ?? ((cardWidth + inset) / totalWidth)
                        dragStart = start
                        resize(to: start - gesture.translation.width / totalWidth)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .offset(x: -5)
    }
}

// MARK: - Thread picker popover

private struct PCodeBtwThreadPickerPopover: View {
    let summaries: [PCodeAsideThreadSummary]
    let activeThreadID: String
    let onSelect: (String) -> Void

    @State private var focused: Int?
    @Namespace private var highlightNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PCodeCardHeader(icon: "bubble.left.and.bubble.right", title: "Side Threads", shortcut: "⌃\\") {
                PCodeCardBadge(text: "\(summaries.count)")
            }
            PCodeCardDivider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(summaries.enumerated()), id: \.element.id) { index, summary in
                            row(summary, index: index).id(index)
                        }
                    }
                    .animation(PCodeMotion.selectionGlide(reduceMotion: reduceMotion), value: focused)
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: focused) { _, index in
                    if let index { proxy.scrollTo(index) }
                }
            }
        }
        .padding(PCodeFloatingCard.padding)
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

    private func row(_ summary: PCodeAsideThreadSummary, index: Int) -> some View {
        let active = summary.id == activeThreadID
        let subtitle = subtitleText(summary)

        return Button {
            onSelect(summary.id)
        } label: {
            PCodeCardRow(highlighted: focused == index, namespace: highlightNamespace) {
                HStack(alignment: .top, spacing: 8) {
                    statusBadge(summary, active: active)
                        .frame(width: 14, height: 16)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(PCodeBtwDrawerContent.excerpt(summary.first.question))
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
                    PCodeCardCheckmark()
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
            ? PCodeBtwDrawerContent.excerpt(summary.first.question)
            : "\(PCodeBtwDrawerContent.excerpt(summary.first.question)), \(subtitle)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private func statusBadge(_ summary: PCodeAsideThreadSummary, active: Bool) -> some View {
        if summary.isRunning {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
        } else if summary.hasUnread {
            Circle()
                .fill(Color.orange)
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

    private func subtitleText(_ summary: PCodeAsideThreadSummary) -> String {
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
/// Thinking when idle, orange while open or a thread is running or ready.
struct PCodeBtwStripPill: View {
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
        if isOpen { return .orange }
        if active { return Color.primary.opacity(0.85) }
        return Color.secondary.opacity(threadCount > 0 ? 1 : 0.7)
    }

    private var fill: Color {
        if isOpen { return Color.orange.opacity(hovered ? 0.22 : 0.16) }
        if hovered { return Color.primary.opacity(0.08) }
        return active ? Color.primary.opacity(0.06) : .clear
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(active ? Color.orange : foreground)
                let text = density.showsLabels
                    ? label : Self.compactLabel(running: running, ready: ready, threadCount: threadCount)
                if !text.isEmpty {
                    Text(text)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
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

/// Header "new side thread" button, sized and hovered like `PCodeBtwCloseButton`.
private struct PCodeBtwNewThreadButton: View {
    let color: Color
    let isDark: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var body: some View {
        // Clicking disables it under the pointer, so hover alone would leave it lit.
        let lit = hovered && isEnabled
        Button(action: action) {
            Image(systemName: "plus.bubble")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color.opacity(lit ? 0.85 : 0.5))
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(color.opacity(lit ? (isDark ? 0.10 : 0.07) : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("New side thread")
        .accessibilityLabel("New side thread")
    }
}

private struct PCodeBtwHeaderPill<Label: View>: View {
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

private struct PCodeBtwQuickActionButton: View {
    let icon: String
    let title: String
    let foreground: Color
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(foreground.opacity(isEnabled ? 0.65 : 0.28))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .contentShape(Capsule())
        }
        .modifier(PCodeComposerControl())
    }
}
