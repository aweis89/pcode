import AppKit

/// A session's changed files over the dimmed conversation, one diff at a time. Two fingers
/// sideways, the arrow keys or the buttons at the sides go to the next; a click outside the diff,
/// Space or Escape goes back. `MediaViewer` is the same for pictures.
final class ChangedFilesViewer: NSView {
    typealias File = SessionResults.ChangedFile

    /// Where the diffs come from and go to.
    struct Source {
        var diff: (File) -> FileDiff?
        /// Reads the patches `diff` needs.
        var load: (() async -> Void)?
        /// Shows a file's diff in the side panel, where there is one.
        var openInInspector: ((File) -> Void)?
        /// Names lines picked in a diff in the session's message, where it has one.
        var reference: ((LineReference, LineSnippet?) -> Void)?
    }

    private static let maxWidth: CGFloat = 1100
    private static let fontScale: CGFloat = 0.88
    /// How often the diff on screen is looked up again, as its file can be edited meanwhile.
    private static let refreshInterval: TimeInterval = 0.5

    private let files: [File]
    private let source: Source
    private let theme: TranscriptTheme
    private(set) var index: Int
    /// Set by whoever put it on screen.
    var onDismiss: () -> Void = {}

    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let header = NSStackView()
    private let message = NSTextField(labelWithString: "")
    let card = RowPeekView()
    private lazy var inspectorButton = MediaIconButton("sidebar.right", "Open diff in Inspector") { [weak self] in
        guard let self else { return }
        let file = file
        onDismiss()
        source.openInInspector?(file)
    }
    private lazy var closeButton = MediaIconButton("xmark", "Close") { [weak self] in self?.onDismiss() }
    private lazy var previous = MediaIconButton("chevron.left", "Previous file") { [weak self] in self?.step(-1) }
    private lazy var next = MediaIconButton("chevron.right", "Next file") { [weak self] in self?.step(1) }

    private(set) var shownDiff: FileDiff? {
        didSet {
            guard shownDiff != oldValue else { return }
            card.setAccessibilityValue(shownDiff.map(Self.spoken))
        }
    }
    /// What `card` was last laid out for.
    private var laidOut: (diff: FileDiff, room: CGSize, typography: TypographySnapshot, selection: DiffSelection?)?
    private var cardSize = CGSize.zero
    private var isReading = false
    private var refreshTimer: Timer?
    private var swipeOffset: CGFloat = 0
    private lazy var swiper = SlideSwiper(
        view: self, canStep: { [weak self] event in
            (self?.files.count ?? 0) > 1 && !event.modifierFlags.contains(.command)
        },
        onDrag: { [weak self] in
            self?.swipeOffset = $0
            self?.needsLayout = true
        },
        onFinish: { [weak self] in self?.finishSwipe(by: $0) })

    private var file: File { files[index] }

    /// `files` must not be empty.
    init(files: [File], index: Int, theme: TranscriptTheme, source: Source) {
        self.files = files
        self.index = min(max(0, index), files.count - 1)
        self.theme = theme
        self.source = source
        super.init(frame: .zero)
        title.font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = .white
        // The file's name is at the end.
        title.lineBreakMode = .byTruncatingHead
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        message.font = .systemFont(ofSize: 13)
        message.textColor = .white.withAlphaComponent(0.65)
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        header.orientation = .horizontal
        header.spacing = 10
        for view in [title, detail, gap, inspectorButton, closeButton] { header.addArrangedSubview(view) }
        inspectorButton.isHidden = source.openInInspector == nil
        previous.isHidden = files.count < 2
        next.isHidden = files.count < 2
        card.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        card.fillsWindow(cornerRadius: 8)
        card.onReference = source.reference.map { [weak self] reference in
            { lines, snippet in
                self?.onDismiss()
                reference(lines, snippet)
            }
        }
        card.onSelectionChange = { [weak self] in self?.needsLayout = true }
        // Hidden from VoiceOver as a hover card, but here it is what there is to read.
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.staticText)
        for view in [card, message, header, previous, next] { addSubview(view) }
        let ring = [self, inspectorButton, closeButton, previous, next]
        for (view, following) in zip(ring, ring.dropFirst() + [self]) { view.nextKeyView = following }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityModal(true)
        show()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { refreshTimer?.invalidate() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        swiper.windowChanged()
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard window != nil else { return }
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        guard let load = source.load else { return }
        // The card this opened from was reading them too, and stops as it closes.
        isReading = true
        refresh()
        Task { [weak self] in
            await load()
            self?.isReading = false
            self?.refresh()
        }
    }

    // MARK: Showing a file

    private func show() {
        title.stringValue = file.path
        title.toolTip = file.path
        detail.attributedStringValue = facts(of: file)
        setAccessibilityLabel("\(file.path), \(index + 1) of \(files.count)")
        shownDiff = source.diff(file)
        card.clearSelection()
        laidOut = nil
        updateMessage()
        needsLayout = true
    }

    private func refresh() {
        // A file can lose its diff for a moment while the changes are read again.
        if let latest = source.diff(file) { shownDiff = latest }
        updateMessage()
        needsLayout = true
    }

    /// The diff's lines, with a word for the color of the changed ones.
    static func spoken(_ diff: FileDiff) -> String {
        diff.hunks.flatMap(\.lines).map { line in
            switch line.kind {
            case .added: "Added: \(line.text)"
            case .deleted: "Removed: \(line.text)"
            default: line.text
            }
        }.joined(separator: "\n")
    }

    private func updateMessage() {
        card.isHidden = shownDiff == nil
        message.isHidden = shownDiff != nil
        message.stringValue = isReading ? "Reading the diff…" : "No lines to show for this file"
    }

    private func facts(of file: File) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let parts: [(String, NSColor)] = [
            (file.added > 0 ? "+\(file.added)" : "", .systemGreen),
            (file.removed > 0 ? "−\(file.removed)" : "", .systemRed),
            (files.count > 1 ? "\(index + 1) of \(files.count)" : "", .white.withAlphaComponent(0.65)),
        ]
        let text = NSMutableAttributedString()
        for (part, color) in parts where !part.isEmpty {
            text.append(NSAttributedString(
                string: (text.length > 0 ? "  " : "") + part, attributes: [.font: font, .foregroundColor: color]))
        }
        return text
    }

    func step(_ by: Int) { jump(to: (index + by + files.count) % files.count, from: by) }

    private func jump(to target: Int, from side: Int) {
        guard target != index else { return }
        index = target
        show()
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
            .announcement: "\(file.path), \(index + 1) of \(files.count)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
        layoutSubtreeIfNeeded()
        SlideMotion.settle(card, from: CGFloat(side.signum()) * SlideMotion.entrance, fades: true)
    }

    private func finishSwipe(by slides: Int) {
        let from = swipeOffset
        swipeOffset = 0
        needsLayout = true
        if slides != 0 { return step(slides) }
        layoutSubtreeIfNeeded()
        SlideMotion.settle(card, from: from)
    }

    // MARK: Layout and input

    override func layout() {
        super.layout()
        header.frame = CGRect(
            x: 16, y: max(MediaViewer.headerTopInset, safeAreaInsets.top + 8),
            width: max(0, bounds.width - 32), height: MediaViewer.headerHeight)
        let top = header.frame.maxY + 10
        let area = CGRect(
            x: 48, y: top, width: max(1, bounds.width - 96), height: max(1, bounds.height - top - 20))
        previous.frame = CGRect(x: 12, y: area.midY - 14, width: 24, height: 28)
        next.frame = CGRect(x: bounds.width - 36, y: area.midY - 14, width: 24, height: 28)
        message.sizeToFit()
        message.setFrameOrigin(CGPoint(
            x: (area.midX - message.frame.width / 2).rounded() + swipeOffset, y: area.midY.rounded()))
        guard let shownDiff else { return }
        // One width for all, so stepping changes only what is in it.
        let room = CGSize(width: min(area.width, Self.maxWidth), height: area.height)
        let typography = Typography.shared.snapshot
        if laidOut.map({
            $0.diff != shownDiff || $0.room != room || $0.typography != typography || $0.selection != card.selection
        }) ?? true {
            cardSize = card.configure(
                diff: shownDiff, keepsScroll: laidOut != nil, fillsWidth: true, fontScale: Self.fontScale,
                maxWidth: room.width, maxHeight: room.height, typography: typography, theme: theme)
            laidOut = (shownDiff, room, typography, card.selection)
        }
        // Level tops: a short file's diff starts where a long one's does.
        card.frame = CGRect(
            origin: CGPoint(x: (area.midX - cardSize.width / 2).rounded() + swipeOffset, y: area.minY), size: cardSize)
    }

    override func mouseDown(with event: NSEvent) {
        // A diff that fits leaves its clicks to what is under it.
        guard card.isHidden || !card.frame.contains(convert(event.locationInWindow, from: nil)) else { return }
        onDismiss()
    }

    override func cancelOperation(_ sender: Any?) { onDismiss() }
    /// The conversation under this stays where it is.
    override func scrollWheel(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return }
        switch event.keyCode {
        case 53, 49: onDismiss()
        case 123: step(-1)
        case 124: step(1)
        case 115: jump(to: 0, from: -1)
        case 119: jump(to: files.count - 1, from: 1)
        case 125: scroll(by: 60)
        case 126: scroll(by: -60)
        case 121: scroll(by: card.bounds.height * 0.9)
        case 116: scroll(by: -card.bounds.height * 0.9)
        case 48 where event.modifierFlags.contains(.shift): window?.selectPreviousKeyView(nil)
        case 48: window?.selectNextKeyView(nil)
        // Nothing under the scrim should hear the rest.
        default: break
        }
    }

    private func scroll(by dy: CGFloat) {
        guard !card.isHidden, let view = card.diffScrollView, let document = view.documentView else { return }
        let most = max(0, document.frame.height - view.contentView.bounds.height)
        view.contentView.scroll(to: CGPoint(x: 0, y: min(most, max(0, view.contentView.bounds.minY + dy))))
        view.reflectScrolledClipView(view.contentView)
    }
}
