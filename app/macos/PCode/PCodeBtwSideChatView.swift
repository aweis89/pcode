import AppKit
import SwiftUI

// MARK: - Adaptive layout geometry

/// Sizing rules for the native `/btw` side chat: sits side-by-side on the right
/// when the pane is wide enough (never blocking the main conversation), and
/// falls back to a Peek-style floating card on narrower panes.
enum PCodeBtwSideChatLayout {
    static let splitThreshold: CGFloat = 820
    static let minMainWidth: CGFloat = 440
    static let minCardWidth: CGFloat = 340
    static let maxCardWidth: CGFloat = 640
    static let defaultFraction: CGFloat = 0.42
    static let maxSplitFraction: CGFloat = 0.55
    static let maxOverlayFraction: CGFloat = 0.80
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
        if isOverlay {
            let ceiling = max(floor, min(maxCardWidth, totalWidth * maxOverlayFraction))
            return min(ceiling, max(floor, totalWidth * fraction))
        }
        let maxByMain = max(floor, totalWidth - minMainWidth - trailingInset - splitGap)
        let ceiling = max(floor, min(maxCardWidth, min(maxByMain, totalWidth * maxSplitFraction)))
        return min(ceiling, max(floor, totalWidth * fraction))
    }

    /// Width reserved beside the main conversation in side-by-side mode.
    static func reservedSplitWidth(cardWidth: CGFloat) -> CGFloat {
        cardWidth + trailingInset + splitGap
    }

    /// Maximum height for the `/btw` completion menu above its mini-composer input so it
    /// stays below the card header and inside the clipped card frame.
    static func completionMaxHeight(transcriptHeight: CGFloat) -> CGFloat {
        // The input sits 6pt below the transcript (plus any banners); leaving `margin` above
        // the input guarantees at least 6pt clearance under the header divider.
        max(0, floor(transcriptHeight - PCodeCompletionLayer.margin))
    }
}

// MARK: - Dedicated mini-chat input

/// AppKit-backed multiline text view for `/btw` follow-ups so the main composer
/// stays dedicated to the main conversation.
final class PCodeBtwInputTextView: NSTextView {
    enum Action: Equatable {
        case submit
        case newline
        case close
        case nextThread
        /// While the completion menu is open.
        case menuPrevious
        case menuNext
        case menuAccept
        case menuClose
        /// Tab with the menu closed: open completion, never type a tab.
        case complete
    }

    var onAction: ((Action) -> Bool)?
    /// Whether the completion menu is open (it takes Tab, arrows, Escape, Ctrl+L/N/P).
    var isMenuOpen: () -> Bool = { false }
    var onTextChange: ((_ text: String, _ caret: NSRange) -> Void)?
    var onCaretMove: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onWidthChange: (() -> Void)?
    var placeholder = "Ask a follow-up…" { didSet { needsDisplay = true } }
    var placeholderColor = NSColor.placeholderTextColor { didSet { needsDisplay = true } }
    private var pendingFocus = false
    private var lastFrameWidth: CGFloat = 0

    func requestFocus() {
        if let window {
            pendingFocus = false
            window.makeFirstResponder(self)
        } else {
            pendingFocus = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingFocus, let window {
            pendingFocus = false
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastFrameWidth) > 0.5 {
            lastFrameWidth = newSize.width
            onWidthChange?()
        }
    }

    static func action(
        keyCode: UInt16,
        characters: String?,
        modifiers: NSEvent.ModifierFlags,
        menuOpen: Bool = false
    ) -> Action? {
        let mods = modifiers.intersection([.shift, .control, .option, .command])
        if menuOpen {
            switch (keyCode, mods) {
            case (48, []): return .menuAccept        // Tab
            case (126, []): return .menuPrevious     // Up
            case (125, []): return .menuNext         // Down
            case (53, []): return .menuClose         // Escape
            default: break
            }
            if mods == .control {
                switch characters?.lowercased() {
                case "l": return .menuAccept
                case "p": return .menuPrevious
                case "n": return .menuNext
                default: break
                }
            }
        }
        if keyCode == 48, mods.isEmpty { return .complete }
        if keyCode == 53, mods.isEmpty { return .close }
        let isReturn = keyCode == 36 || keyCode == 76
        if isReturn {
            switch mods {
            case []: return .submit
            case .shift, .option: return .newline
            default: return nil
            }
        }
        if mods == .control {
            switch characters?.lowercased() {
            case "j": return .newline
            case "q": return .close
            case "\\": return .nextThread
            default: return nil
            }
        }
        if mods == .command, characters?.lowercased() == "w" {
            return .close
        }
        return nil
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(),
           let action = Self.action(
               keyCode: event.keyCode,
               characters: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags,
               menuOpen: isMenuOpen()
           )
        {
            if action == .newline {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if onAction?(action) == true { return }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if window?.firstResponder === self, !hasMarkedText(),
           mods == .control || mods == .command,
           let action = Self.action(
               keyCode: event.keyCode,
               characters: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags,
               menuOpen: isMenuOpen()
           ),
           action != .newline
        {
            return onAction?(action) == true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChange?(string, selectedRange())
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !stillSelecting { onCaretMove?() }
    }

    /// Where the character at `location` starts, in this view's coordinates: the
    /// completion menu hangs from the start of the word it completes.
    func characterOrigin(at location: Int) -> NSPoint? {
        guard let window else { return nil }
        let length = (string as NSString).length
        let range = NSRange(location: max(0, min(location, length)), length: 0)
        let screen = firstRect(forCharacterRange: range, actualRange: nil)
        guard screen != .zero else { return nil }
        let inWindow = window.convertFromScreen(screen)
        return convert(inWindow, from: nil).origin
    }

    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let inset = textContainerInset
        let padding = textContainer?.lineFragmentPadding ?? 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: placeholderColor,
        ]
        (placeholder as NSString).draw(
            at: NSPoint(x: inset.width + padding, y: inset.height),
            withAttributes: attrs
        )
    }
}

/// Reference box holding the focus callback without mutating SwiftUI `@State` during `makeNSView`.
private final class PCodeBtwFocusBox {
    var focus: (() -> Void)?
    /// The input's text view, for the File pill and completion menu anchoring/insertion.
    weak var textView: PCodeBtwInputTextView?
}

/// Auto-growing SwiftUI bridge for `PCodeBtwInputTextView`.
private struct PCodeBtwInputEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var isFocused: Bool
    let placeholder: String
    let foreground: NSColor
    let accent: NSColor
    let consumeFocusOnMount: () -> Bool
    let focusGeneration: Int
    let focusBox: PCodeBtwFocusBox
    let isMenuOpen: () -> Bool
    let onTextChange: (_ text: String, _ caret: Int) -> Void
    let onCaretMove: (_ text: String, _ caret: Int) -> Void
    let onAction: (PCodeBtwInputTextView.Action) -> Bool

    private static let minHeight: CGFloat = 22
    private static let maxHeight: CGFloat = 96

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay

        let textView = PCodeBtwInputTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 12.5, weight: .regular)
        textView.textContainerInset = NSSize(width: 2, height: 3)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scroll.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.lastFocusGeneration = focusGeneration
        wire(textView, coordinator: context.coordinator)
        applyStyle(textView)

        focusBox.focus = { [weak textView] in
            textView?.requestFocus()
        }
        focusBox.textView = textView
        if consumeFocusOnMount() {
            textView.requestFocus()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        focusBox.focus = { [weak textView] in
            textView?.requestFocus()
        }
        focusBox.textView = textView
        wire(textView, coordinator: context.coordinator)
        applyStyle(textView)
        if textView.string != text {
            textView.string = text
            textView.needsDisplay = true
            recomputeHeight(textView)
        }
        if context.coordinator.lastFocusGeneration != focusGeneration {
            context.coordinator.lastFocusGeneration = focusGeneration
            _ = consumeFocusOnMount()
            textView.requestFocus()
        }
    }

    private func applyStyle(_ textView: PCodeBtwInputTextView) {
        textView.textColor = foreground
        textView.insertionPointColor = accent
        textView.placeholder = placeholder
        textView.placeholderColor = foreground.withAlphaComponent(0.38)
        textView.typingAttributes = [
            .font: textView.font ?? NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: foreground,
        ]
    }

    private func wire(_ textView: PCodeBtwInputTextView, coordinator: Coordinator) {
        textView.isMenuOpen = isMenuOpen
        textView.onTextChange = { [weak textView] updated, caret in
            if text != updated { text = updated }
            onTextChange(updated, caret.location)
            if let textView { recomputeHeight(textView) }
        }
        textView.onCaretMove = { [weak textView] in
            guard let textView else { return }
            onCaretMove(textView.string, textView.selectedRange().location)
        }
        textView.onWidthChange = { [weak textView] in
            if let textView { recomputeHeight(textView) }
        }
        textView.onFocusChange = { focused in
            if isFocused != focused { isFocused = focused }
        }
        textView.onAction = onAction
        recomputeHeight(textView)
        _ = coordinator
    }

    private func recomputeHeight(_ textView: PCodeBtwInputTextView) {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2
        let clamped = min(Self.maxHeight, max(Self.minHeight, ceil(used)))
        if abs(height - clamped) > 0.5 {
            DispatchQueue.main.async { height = clamped }
        }
    }

    final class Coordinator {
        weak var textView: PCodeBtwInputTextView?
        var lastFocusGeneration = 0
    }
}

// MARK: - Side chat card

/// Integrated native `/btw` side chat card for workspace session panes:
/// Peek-inspired floating surface on the right with native thread switching,
/// live transcript streaming, one-click summarize/merge, dedicated follow-up
/// mini-composer, and a subtle `>>` close button.
struct PCodeBtwSideChatCard: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var drawer: PCodeDrawer
    @ObservedObject var model: PCodeBtwThreadModel
    @ObservedObject private var typography = PCodeTypography.shared
    let elevatedShadow: Bool
    let usesOverlayClamp: Bool
    let totalWidth: CGFloat
    let cardWidth: CGFloat
    /// When `/btw` occupies an open split inspector column, dragging its left edge resizes that split.
    var onResizeInspector: ((CGFloat) -> Void)? = nil
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    @State private var draft = ""
    @State private var inputHeight: CGFloat = 22
    @State private var inputFocused = false
    @State private var showThreadPicker = false
    @State private var dragStart: CGFloat?
    @State private var focusBox = PCodeBtwFocusBox()
    /// The model and effort the pills chose for what this side chat sends next; nil
    /// keeps the thread's own (or the conversation's, for a new thread).
    @State private var targetModel: String?
    @State private var targetEffort: String?
    @State private var filePicker: PCodePicker?
    @State private var modelPicker: PCodePicker?
    @State private var effortPopoverShown = false
    /// When each pill's popover last closed from a click outside: that click, landing on
    /// its own pill, must not open it again (as the main composer's `justDismissed`).
    @State private var popoverDismissedAt: [String: Date] = [:]
    /// A first question sent from a new thread and still in the input, waiting for its
    /// thread to open: sending it again would start a second thread.
    @State private var sentFirstQuestion: String?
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
    private var effectiveModel: String { targetModel ?? inheritedModel }
    /// The conversation's effort, or nil when its model has no effort control.
    private var sessionEffort: String? { PCodeSessionMetadataDisplay.normalizedEffort(session.state.effort) }
    /// The effort the next question asks at without an effort pick, as the host reads it
    /// (`follow_up_target`): a picked model alone runs at its own default (the
    /// conversation's model at the conversation's effort), else the thread's effort.
    private var inheritedEffort: String {
        if let targetModel {
            return targetModel == session.state.model ? sessionEffort ?? "default" : "default"
        }
        if let last = asides.last {
            if !last.effort.isEmpty { return last.effort }
            if !last.model.isEmpty { return "default" }
        }
        return sessionEffort ?? "default"
    }
    private var effectiveEffort: String { targetEffort ?? inheritedEffort }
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
                    onFocusTerminal: { focusInput() },
                    onClose: { dismissAndRefocusMain() },
                    onNextThread: { _ = session.nextBtwThread() },
                    onInspectFile: onInspectFile,
                    onMake: { drawer.contentView = $0 }
                )
                .padding(.top, 4)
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

            miniComposer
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
        .onChange(of: model.thread) { old, _ in
            session.btwError = nil
            session.refreshBtwCompletionCatalog()
            session.btwCompletion.close()
            // The pills show the newly shown thread's own model and effort again, and a
            // pick still open would otherwise apply to a thread it wasn't opened for.
            targetModel = nil
            targetEffort = nil
            filePicker?.cancel()
            modelPicker?.cancel()
            effortPopoverShown = false
            // A first question stays in the input until its thread opens (`submitBtw`).
            if old == PCodeComposerSession.newBtwThread { draft = "" }
            sentFirstQuestion = nil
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
                dismissAndRefocusMain()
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
        let label = first?.label ?? ""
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

                if !label.isEmpty {
                    Text("· \(label)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(muted)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }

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
                    focusInput()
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

    // MARK: Mini-chat composer

    private var miniComposer: some View {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !trimmed.isEmpty && !isThreadRunning

        return VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 6) {
                PCodeBtwInputEditor(
                    text: $draft,
                    height: $inputHeight,
                    isFocused: $inputFocused,
                    placeholder: isNewThread
                        ? "Start a side thread…"
                        : (isThreadRunning ? "Draft a reply…" : "Reply in side thread…"),
                    foreground: NSColor(foreground),
                    accent: theme.accent,
                    consumeFocusOnMount: { drawer.consumePendingInputFocus() },
                    focusGeneration: drawer.focusInputGeneration,
                    focusBox: focusBox,
                    isMenuOpen: { session.btwCompletion.isOpen },
                    onTextChange: { updated, caret in
                        if session.btwError != nil { session.btwError = nil }
                        session.btwCompletion.update(text: updated, caret: caret)
                    },
                    onCaretMove: { current, caret in
                        guard session.btwCompletion.isOpen else { return }
                        session.btwCompletion.update(text: current, caret: caret)
                    },
                    onAction: { handleInputAction($0) }
                )
                .frame(height: inputHeight)

                if isThreadRunning {
                    Button {
                        session.cancelBtw()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.orange.opacity(0.88)))
                    }
                    .buttonStyle(.plain)
                    .help("Stop side answer (/stop)")
                    .accessibilityLabel("Stop side answer")
                } else {
                    Button {
                        submitDraft()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(canSend ? Color.white : foreground.opacity(0.32))
                            .frame(width: 24, height: 24)
                            .background(
                                Circle().fill(
                                    canSend
                                        ? Color.orange
                                        : foreground.opacity(isDark ? 0.08 : 0.06)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help(isNewThread ? "Ask side question (↩)" : "Send follow-up (↩)")
                    .accessibilityLabel(isNewThread ? "Ask side question" : "Send follow-up")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 7)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(foreground.opacity(isDark ? 0.055 : 0.038))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        inputFocused
                            ? Color.orange.opacity(isDark ? 0.55 : 0.65)
                            : foreground.opacity(isDark ? 0.11 : 0.10),
                        lineWidth: 1
                    )
            )
            .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: inputFocused)
            .overlay(alignment: .topLeading) {
                PCodeComposerCompletionLayer(
                    completion: session.btwCompletion,
                    maxWidth: max(0, cardWidth - 20),
                    maxHeight: transcriptHeight > 0
                        ? PCodeBtwSideChatLayout.completionMaxHeight(transcriptHeight: transcriptHeight)
                        : nil,
                    anchorX: { btwMenuAnchorX() },
                    onAccept: { acceptBtwCompletionRow($0) }
                )
            }
            .zIndex(2)

            composerPills

            if hasSettledAnswer && !isThreadRunning || !bridgedStatus.isEmpty {
                quickActionBar
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    // MARK: File, model and effort pills

    /// The side chat's File, model and effort pills: a file is
    /// named in its input, and the model and effort go along with what it sends next.
    private var composerPills: some View {
        let modelParts = PCodeSessionMetadataDisplay.splitModel(effectiveModel)
        return HStack(spacing: 5) {
            Button { openFilePicker() } label: {
                pillLabel {
                    Image(systemName: "at")
                        .font(.system(size: 10, weight: .semibold))
                    Text("File")
                        .font(.system(size: 10.5, weight: .medium))
                }
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .help("Insert a file reference")
            .pickerPopover(filePicker, dismiss: { dismissPopover("file") { filePicker?.cancel() } }) { picker in
                PCodeNativePickerView(
                    picker: picker, title: "Insert File", icon: "at", shortcut: nil,
                    placeholder: "Search files", rowText: PCodeNativePickerView.fileText)
                    .frame(width: 380)
            }

            if !modelParts.name.isEmpty {
                Button { openModelPicker() } label: {
                    pillLabel {
                        if let provider = modelParts.provider {
                            Text(provider)
                                .font(.system(size: 10, weight: .regular))
                                .foregroundStyle(foreground.opacity(0.4))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Text(modelParts.name)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(foreground.opacity(0.35))
                    }
                }
                .buttonStyle(.plain)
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
                    pillLabel(tint: effectiveEffort.lowercased() != "default" ? Color.orange : nil) {
                        Image(systemName: "brain")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(effectiveEffort)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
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
                        targetEffort = level == inheritedEffort ? nil : level
                        focusInput()
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
    }

    private func pillLabel<Content: View>(
        tint: Color? = nil, @ViewBuilder _ content: () -> Content
    ) -> some View {
        HStack(spacing: 3) { content() }
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(tint.map { $0.opacity(0.9) } ?? foreground.opacity(0.62))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(foreground.opacity(isDark ? 0.07 : 0.05)))
            .contentShape(Capsule())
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
            guard let id, let textView = focusBox.textView else { return }
            PCodeComposerSession.insertReference(PCodeFileIndex.Item(path: id), into: textView)
            session.btwCompletion.close()
            DispatchQueue.main.async { focusInput() }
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
            targetModel = choice == inheritedModel ? nil : choice
            DispatchQueue.main.async { focusInput() }
        }
        guard picker.payload != nil else { return }
        modelPicker = picker
    }

    private var quickActionBar: some View {
        HStack(spacing: 6) {
            if hasSettledAnswer && !isThreadRunning {
                PCodeBtwQuickActionButton(
                    icon: "text.quote",
                    title: "Summarize",
                    foreground: foreground,
                    isDark: isDark
                ) {
                    session.keepBtwThread(model.thread, action: "summary")
                }
                .help("Send a summary of this thread to the main chat (/summarize)")

                PCodeBtwQuickActionButton(
                    icon: "arrow.triangle.merge",
                    title: "Merge",
                    foreground: foreground,
                    isDark: isDark
                ) {
                    session.keepBtwThread(model.thread, action: "merge")
                }
                .help("Merge this thread into the main conversation (/merge)")
            }

            if !bridgedStatus.isEmpty {
                Text(bridgedStatus.capitalized)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(foreground.opacity(isDark ? 0.07 : 0.05)))
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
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
            let minFrac = min(1, PCodeBtwSideChatLayout.minCardWidth / max(1, totalWidth))
            let maxFrac = usesOverlayClamp
                ? PCodeBtwSideChatLayout.maxOverlayFraction
                : PCodeBtwSideChatLayout.maxSplitFraction
            drawer.sideChatFraction = min(max(minFrac, maxFrac), max(minFrac, fraction))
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

    // MARK: Actions

    private func handleInputAction(_ action: PCodeBtwInputTextView.Action) -> Bool {
        switch action {
        case .submit:
            // First Enter takes a selected completion; the next one sends.
            if let row = session.btwCompletion.chosen {
                takeBtwCompletion(row)
                return true
            }
            submitDraft()
            return true
        case .newline:
            return false
        case .close:
            dismissAndRefocusMain()
            return true
        case .nextThread:
            _ = session.nextBtwThread()
            return true
        case .menuPrevious:
            session.btwCompletion.move(-1)
            return true
        case .menuNext:
            session.btwCompletion.move(1)
            return true
        case .menuAccept:
            if let row = session.btwCompletion.offered { takeBtwCompletion(row) }
            return true
        case .menuClose:
            session.btwCompletion.dismiss()
            return true
        case .complete:
            guard let textView = focusBox.textView else { return true }
            session.btwCompletion.reopen(text: textView.string, caret: textView.selectedRange().location)
            // One candidate: take it, as prompt_toolkit inserts the common part.
            if session.btwCompletion.rows.count == 1, let only = session.btwCompletion.rows.first {
                takeBtwCompletion(only)
            }
            return true
        }
    }

    private func takeBtwCompletion(_ row: PCodeComposerCompletion.Row) {
        guard let textView = focusBox.textView else {
            session.btwCompletion.close()
            return
        }
        let range = row.range
        guard range.location >= 0, NSMaxRange(range) <= (textView.string as NSString).length else {
            session.btwCompletion.close()
            return
        }
        textView.insertText(row.insertion, replacementRange: range)
        session.btwCompletion.close()
    }

    private func acceptBtwCompletionRow(_ index: Int) {
        if let row = session.btwCompletion.row(index) { takeBtwCompletion(row) }
        focusInput()
    }

    private func btwMenuAnchorX() -> CGFloat? {
        guard let row = session.btwCompletion.rows.first, let textView = focusBox.textView else { return nil }
        // Input HStack has `.padding(.leading, 10)` inside the rounded input box.
        return (textView.characterOrigin(at: row.range.location)?.x ?? 0) + 10
    }

    private func submitDraft() {
        session.btwCompletion.close()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if isNewThread, !text.hasPrefix("/") {
            guard sentFirstQuestion != text else { return }
            sentFirstQuestion = text
        }
        let target = PCodeComposerSession.btwTargetWord(model: targetModel, effort: targetEffort)
        let accepted = session.submitBtw(text, target: target) { restored in
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft = restored
            }
        }
        if accepted {
            draft = ""
        }
    }

    private func focusInput() {
        focusBox.focus?()
    }

    private func dismissAndRefocusMain() {
        session.closeBtw()
        session.focus()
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
    let isDark: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(foreground.opacity(hovered ? 0.88 : 0.55))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(foreground.opacity(hovered ? (isDark ? 0.10 : 0.07) : (isDark ? 0.045 : 0.03)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
