import AppKit
import SwiftUI
import WebKit

/// An HTML file as a working page in the Files tab, beside the conversation. When the file
/// changes the new page loads out of sight, takes over the place the reader had scrolled to,
/// and then shows, so working on one with the agent doesn't blink.
struct PagePreview: NSViewRepresentable {
    let file: URL
    /// The file as it is saved.
    let html: String
    let ask: (ComposerQuote) -> Void
    let showSource: () -> Void

    func makeNSView(context: Context) -> PagePreviewView { PagePreviewView(file: file, ask: ask, showSource: showSource) }
    func updateNSView(_ view: PagePreviewView, context: Context) { view.show(html) }
    static func dismantleNSView(_ view: PagePreviewView, coordinator: ()) { view.close() }
}

final class PagePreviewView: NSView {
    private let file: URL
    private let ask: (ComposerQuote) -> Void
    private let showSource: () -> Void
    private(set) var page: WebPageView?
    /// The next one, until it has loaded.
    private(set) var coming: WebPageView?
    private(set) var marker: PageMarker?
    /// The file as last saved, which waits while the reader marks the page they see.
    private var wanted: String?
    private var pageHTML: String?
    private var comingHTML: String?
    private let bar = NSStackView()
    private let status = NSTextField(labelWithString: "")
    private(set) lazy var askButton = MediaIconButton("text.bubble", "Add to Message") { [weak self] in self?.addPage() }
    private(set) lazy var markButton = MediaIconButton("cursorarrow.rays", MediaViewer.markLabel) { [weak self] in self?.toggleMarking() }
    private lazy var largeButton = MediaIconButton("arrow.up.left.and.arrow.down.right", "Open large view") { [weak self] in
        guard let self else { return }
        _ = WorkspacePreview.showMedia([file], at: 0, ask: ask, source: { [showSource] _ in showSource() }, from: self)
    }
    private static let barHeight: CGFloat = 30
    /// Show the new page by then, however slow a library of its is.
    private static let secondsToLoad: TimeInterval = 5

    init(file: URL, ask: @escaping (ComposerQuote) -> Void, showSource: @escaping () -> Void = {}) {
        self.file = file
        self.ask = ask
        self.showSource = showSource
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.init(1), for: .horizontal)
        for button in [askButton, markButton, largeButton] { button.contentTintColor = .secondaryLabelColor }
        for view in [status, askButton, markButton, largeButton] { bar.addArrangedSubview(view) }
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func show(_ html: String) {
        guard html != wanted else { return }
        wanted = html
        loadWanted()
    }

    private func loadWanted() {
        guard marker == nil, let wanted, wanted != (coming == nil ? pageHTML : comingHTML) else { return }
        dropComing()
        // Changed back to what shows.
        guard wanted != pageHTML else { return }
        let next = WebPageView(Data(wanted.utf8))
        coming = next
        comingHTML = wanted
        next.onStop = { [weak self, weak next] in next.map { self?.stopped($0) } }
        next.onLoad = { [weak self, weak next] in next.map { self?.swap(to: $0) } }
        // Under the page showing now: one out of the window would not run its animations.
        addSubview(next, positioned: .below, relativeTo: page ?? bar)
        needsLayout = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.secondsToLoad) { [weak self, weak next] in
            next.map { self?.swap(to: $0) }
        }
    }

    private func dropComing() {
        coming?.close()
        coming?.removeFromSuperview()
        coming = nil
        comingHTML = nil
    }

    private func stopped(_ stopped: WebPageView) {
        if stopped === coming, page != nil {
            // The one before still works. Kept as `pageHTML`, so only another save tries again.
            pageHTML = comingHTML
            dropComing()
            status.stringValue = "The new version stopped working"
        } else {
            if stopped === coming { finish(stopped) }
            status.stringValue = "This page stopped working"
        }
    }

    private func swap(to next: WebPageView) {
        guard next === coming else { return }
        guard let old = page else { return finish(next) }
        Task { [weak self] in
            await next.scroll(to: old.scrolled())
            self?.finish(next)
        }
    }

    private func finish(_ next: WebPageView) {
        // Another save may have come in between.
        guard next === coming else { return }
        // What is being marked stays; this is loaded again afterwards.
        guard marker == nil else { return dropComing() }
        let hadKeyboard = page?.isFocused == true
        page?.close()
        page?.removeFromSuperview()
        page = next
        pageHTML = comingHTML
        coming = nil
        comingHTML = nil
        status.stringValue = ""
        if hadKeyboard { window?.makeFirstResponder(next) }
        askButton.show("text.bubble", "Add to Message")
        Task { [weak self] in
            guard await next.offersSettings(), let self, page === next else { return }
            askButton.show("slider.horizontal.3", MediaViewer.settingsLabel)
        }
    }

    private func addPage() {
        guard let page else { return }
        Task { [ask, file] in
            (PageMark.quote(await page.settings(), of: file) ?? MediaActions.quote(file, at: nil)).map(ask)
        }
    }

    func toggleMarking() {
        guard marker == nil else { return endMarking() }
        guard let page else { return }
        let marker = PageMarker(page, file: file)
        marker.selector.onCancel = { [weak self] in self?.endMarking() }
        marker.onAdd = { [weak self, weak marker, ask] quote, isLast in
            // Also when the panel has closed since.
            ask(quote)
            if isLast, let self, self.marker === marker { endMarking() }
        }
        marker.onFail = { [weak self] in self?.status.stringValue = "Couldn’t read that part of the page" }
        self.marker = marker
        addSubview(marker.selector)
        markButton.contentTintColor = .controlAccentColor
        status.stringValue = "Click a part, or drag a box"
        needsLayout = true
        window?.makeFirstResponder(self)
    }

    private func endMarking() {
        marker?.selector.removeFromSuperview()
        marker = nil
        markButton.contentTintColor = .secondaryLabelColor
        status.stringValue = ""
        loadWanted()
    }

    override func cancelOperation(_ sender: Any?) {
        guard let marker else { return super.cancelOperation(sender) }
        if !marker.letGo() { endMarking() }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, marker != nil { return cancelOperation(nil) }
        super.keyDown(with: event)
    }

    override func layout() {
        super.layout()
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Self.barHeight)
        let room = CGRect(
            x: 0, y: Self.barHeight, width: bounds.width, height: max(0, bounds.height - Self.barHeight))
        for page in [page, coming].compactMap({ $0 }) { page.frame = room }
        if let selector = marker?.selector, selector.frame != room {
            selector.frame = room
            selector.limits = selector.bounds
            _ = marker?.letGo()
        }
    }

    func close() {
        for page in [page, coming] { page?.close() }
        marker = nil
    }
}
