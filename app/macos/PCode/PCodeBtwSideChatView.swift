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
    }

    var onAction: ((Action) -> Bool)?
    var onTextChange: ((String) -> Void)?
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
        modifiers: NSEvent.ModifierFlags
    ) -> Action? {
        let mods = modifiers.intersection([.shift, .control, .option, .command])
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
               modifiers: event.modifierFlags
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
               modifiers: event.modifierFlags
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
        onTextChange?(string)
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
    let onUserEdit: () -> Void
    let onSubmit: () -> Void
    let onClose: () -> Void
    let onNextThread: () -> Void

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
        textView.onTextChange = { [weak textView] updated in
            onUserEdit()
            if text != updated { text = updated }
            if let textView { recomputeHeight(textView) }
        }
        textView.onWidthChange = { [weak textView] in
            if let textView { recomputeHeight(textView) }
        }
        textView.onFocusChange = { focused in
            if isFocused != focused { isFocused = focused }
        }
        textView.onAction = { action in
            switch action {
            case .submit:
                onSubmit()
                return true
            case .newline:
                return false
            case .close:
                onClose()
                return true
            case .nextThread:
                onNextThread()
                return true
            }
        }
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
    @EnvironmentObject var ghostty: Ghostty.App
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

    private var isDark: Bool {
        !NSColor(ghostty.config.backgroundColor).isLightColor
    }

    private var colorScheme: ColorScheme { isDark ? .dark : .light }
    private var foreground: Color { ghostty.config.foregroundColor }
    private var muted: Color { foreground.opacity(PCodePickTheme.mutedOpacity) }

    /// Surface slightly lifted from the main window background (like Peek / composer),
    /// shared by both the card chrome and the transcript scroll view so there is no seam.
    private var cardSurfaceNSColor: NSColor {
        let base = NSColor(ghostty.config.backgroundColor)
        return base.blended(withFraction: isDark ? 0.04 : 0.02, of: isDark ? .white : .black) ?? base
    }

    private var cardSurface: Color {
        Color(nsColor: cardSurfaceNSColor)
    }

    private var theme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: cardSurfaceNSColor,
            foreground: NSColor(ghostty.config.foregroundColor)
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
                    items: PCodeBtwThread.items(for: asides, docked: false),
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
                if asides.isEmpty && model.note.isEmpty {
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

            if !model.note.isEmpty {
                noteBanner(model.note, isError: false)
            }
            if let error = session.btwError, !error.isEmpty {
                noteBanner(error, isError: true)
            }

            miniComposer
        }
        .background(cardSurface)
        .clipShape(cardShape)
        .overlay(
            cardShape
                .strokeBorder(cardBorder, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(elevatedShadow ? (isDark ? 0.44 : 0.22) : (isDark ? 0.26 : 0.10)),
            radius: elevatedShadow ? 22 : 12,
            x: -2,
            y: elevatedShadow ? 8 : 3
        )
        .overlay(alignment: .leading) {
            resizeStrip
        }
        .environment(\.colorScheme, colorScheme)
        .onChange(of: model.thread) { _, _ in
            session.btwError = nil
        }
    }

    // MARK: Header & native thread switcher

    private func header(fonts: PCodePickFonts) -> some View {
        HStack(spacing: 6) {
            // Subtle warm /btw badge
            Text("btw")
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
        let title = first.map { PCodeBtwDrawerContent.excerpt($0.question) } ?? "Side thread"
        let label = first?.label ?? ""
        let multi = summaries.count > 1
        let unreadElsewhere = summaries.contains { $0.id != model.thread && $0.hasUnread }

        return PCodeBtwHeaderPill(foreground: foreground, isDark: isDark, interactive: multi) {
            if !summaries.isEmpty { showThreadPicker.toggle() }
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
        .popover(isPresented: $showThreadPicker, arrowEdge: .bottom) {
            PCodeBtwThreadPickerPopover(
                summaries: summaries,
                activeThreadID: model.thread,
                isDark: isDark,
                onSelect: { id in
                    showThreadPicker = false
                    session.selectBtwThread(id)
                    focusInput()
                }
            )
            .environment(\.colorScheme, colorScheme)
        }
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
                    placeholder: isThreadRunning ? "Draft a follow-up…" : "Ask a follow-up…",
                    foreground: NSColor(foreground),
                    accent: theme.accent,
                    consumeFocusOnMount: { drawer.consumePendingInputFocus() },
                    focusGeneration: drawer.focusInputGeneration,
                    focusBox: focusBox,
                    onUserEdit: { if session.btwError != nil { session.btwError = nil } },
                    onSubmit: { submitDraft() },
                    onClose: { dismissAndRefocusMain() },
                    onNextThread: { _ = session.nextBtwThread() }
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
                    .help("Send follow-up (↩)")
                    .accessibilityLabel("Send follow-up")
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
            .animation(PCodeMotion.micro(reduceMotion: false), value: inputFocused)

            if hasSettledAnswer && !isThreadRunning || !bridgedStatus.isEmpty {
                quickActionBar
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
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

    private var resizeStrip: some View {
        Color.clear
            .frame(width: 10)
            .contentShape(Rectangle())
            .backport.pointerStyle(.resizeLeftRight)
            .onHover { inside in
                if #available(macOS 15, *) { return }
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { gesture in
                        guard totalWidth > 0 else { return }
                        let start = dragStart ?? (cardWidth / totalWidth)
                        dragStart = start
                        let next = start - gesture.translation.width / totalWidth
                        if let onResizeInspector {
                            onResizeInspector(next)
                        } else {
                            let minFrac = min(1, PCodeBtwSideChatLayout.minCardWidth / totalWidth)
                            let maxFrac = usesOverlayClamp
                                ? PCodeBtwSideChatLayout.maxOverlayFraction
                                : PCodeBtwSideChatLayout.maxSplitFraction
                            drawer.sideChatFraction = min(max(minFrac, maxFrac), max(minFrac, next))
                        }
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .offset(x: -5)
    }

    // MARK: Actions

    private func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let accepted = session.submitBtw(text) { restored in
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
    let isDark: Bool
    let onSelect: (String) -> Void

    @State private var hoveredID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Side threads")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(summaries.count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(summaries) { summary in
                        row(summary)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 320)
        }
        .frame(width: 320)
    }

    private func row(_ summary: PCodeAsideThreadSummary) -> some View {
        let active = summary.id == activeThreadID
        let hovered = hoveredID == summary.id
        let subtitle = subtitleText(summary)

        return Button {
            onSelect(summary.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                statusBadge(summary, active: active)
                    .frame(width: 14, height: 16)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(PCodeBtwDrawerContent.excerpt(summary.first.question))
                        .font(.system(size: 12, weight: active ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if active {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        active
                            ? Color.orange.opacity(isDark ? 0.14 : 0.10)
                            : (hovered ? Color.primary.opacity(isDark ? 0.07 : 0.05) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? summary.id : (hoveredID == summary.id ? nil : hoveredID) }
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
                .font(.system(size: 10))
                .foregroundStyle(.red.opacity(0.85))
        } else {
            Circle()
                .fill(Color.primary.opacity(active ? 0.45 : 0.2))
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

/// Clickable `/btw` toggle pill in the composer's status strip: shows running/ready
/// counts or past thread count, and opens or closes the native side chat on click.
struct PCodeBtwStripPill: View {
    let running: Int
    let ready: Int
    let threadCount: Int
    let isOpen: Bool
    let action: () -> Void

    @State private var hovered = false

    private var label: String {
        if running > 0 { return "\(running) btw running" }
        if ready > 0 { return "\(ready) btw ready" }
        return threadCount > 1 ? "btw · \(threadCount)" : "btw"
    }

    private var highlightAccent: Bool {
        isOpen || running > 0 || ready > 0
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(highlightAccent ? Color.orange : Color.secondary.opacity(0.55))
                    .frame(width: 5, height: 5)
                Text(label)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(isOpen ? Color.orange : (ready > 0 || running > 0 ? Color.primary.opacity(0.85) : Color.secondary))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isOpen
                            ? Color.orange.opacity(0.16)
                            : (hovered ? Color.primary.opacity(0.11) : Color.primary.opacity(0.06))
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(isOpen ? "Hide /btw side chat (⌃Q)" : "Open /btw side chat (⌃Q)")
        .accessibilityLabel(label)
    }
}

// MARK: - Subtle button styles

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
