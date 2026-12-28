import AppKit
import CryptoKit
import WebKit

/// An HTML file an agent made, shown as a page. Its scripts run, but it can only load from the
/// CDNs libraries come from: a page draws itself in an answer before anyone chose to open it, so
/// it must not send out what is in it, or reach this Mac's files and servers.
enum WebPage {
    /// The window a page is laid out in for its picture, in points, unless it names its own.
    static let size = CGSize(width: 1000, height: 625)

    /// The window a page asks for, as a mockup of a phone or a dialog does:
    /// `<meta name="viewport" content="width=390, height=844">`. Both must be numbers.
    static func namedSize(in page: Data) -> CGSize? {
        let head = String(decoding: page.prefix(headBytes), as: UTF8.self).replacing(/<!--.*?-->/.dotMatchesNewlines(), with: "")
        guard let tag = head.matches(of: /<meta\s[^>]*>/.ignoresCase()).map(\.output)
            .first(where: { $0.contains(/\sname\s*=\s*["']?viewport["'\s\/>]/.ignoresCase()) }),
            let width = tag.firstMatch(of: /[\s,;"'=]width\s*=\s*(\d{1,5})(?![\d.])/.ignoresCase()).flatMap({ Double($0.1) }),
            let height = tag.firstMatch(of: /[\s,;"'=]height\s*=\s*(\d{1,5})(?![\d.])/.ignoresCase()).flatMap({ Double($0.1) }),
            sizes.contains(width), sizes.contains(height)
        else { return nil }
        return CGSize(width: width, height: height)
    }

    /// Where a page's `<meta>` is looked for.
    private static let headBytes = 16 * 1024
    /// Smaller is a mistake, and larger wouldn't be read at the width of an answer.
    private static let sizes: ClosedRange<Double> = 100...2000

    /// Read from the file itself, for the room the picture needs before it is drawn.
    static func size(of file: URL) -> CGSize {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return size }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: headBytes)).flatMap(namedSize) ?? size
    }

    /// Public hosts of libraries, styles and fonts, and the one way out left to a page. Some serve
    /// anyone's packages, and jsDelivr publishes how often each file is fetched, so a hostile page
    /// could slowly spell something out in what it asks for. Closing that would mean no libraries.
    static let libraryHosts = [
        "cdn.jsdelivr.net", "unpkg.com", "cdnjs.cloudflare.com", "cdn.tailwindcss.com",
        "fonts.googleapis.com", "fonts.gstatic.com",
    ]

    static func isPage(_ file: URL) -> Bool { MarkdownImage.Kind(file) == .page }

    // MARK: The rules

    /// The page's own address. WebKit applies the policy below from the response's headers, so
    /// it holds from the first byte, whatever the page says in its own `<meta>`.
    fileprivate static let scheme = "pcode-page"
    fileprivate static let address = URL(string: "\(scheme)://page/")!

    static let policy: String = {
        let hosts = libraryHosts.map { "https://\($0)" }.joined(separator: " ")
        return [
            "default-src 'none'",
            "script-src 'unsafe-inline' 'unsafe-eval' data: blob: \(hosts)",
            "style-src 'unsafe-inline' data: blob: \(hosts)",
            "font-src data: blob: \(hosts)",
            "img-src data: blob: \(hosts)",
            "media-src data: blob:",
            "worker-src data: blob:",
            // Maps and datasets come from the same places.
            "connect-src data: blob: \(hosts)",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }()

    /// The policy again, for what it doesn't cover: `<link rel=preconnect>` and `dns-prefetch`
    /// reach any host, and a host's name can carry text.
    private static let rules: String = {
        let allowed = ["\(scheme)://page/", "about:", "data:", "blob:"] + libraryHosts.map { "https://\($0)/" }
        let exceptions = allowed.map { start in
            let filter = "^" + start.replacingOccurrences(of: ".", with: "\\\\.")
            return #"{"trigger":{"url-filter":"\#(filter)"},"action":{"type":"ignore-previous-rules"}}"#
        }
        return "[" + ([#"{"trigger":{"url-filter":".*"},"action":{"type":"block"}}"#] + exceptions).joined(separator: ",") + "]"
    }()

    @MainActor private static var compiledRules: WKContentRuleList?

    /// Load the page `view` was configured with, once the rules are in place. Without them it
    /// doesn't load, and `failed` is called.
    @MainActor fileprivate static func load(in view: WKWebView, failed: @escaping @MainActor () -> Void) {
        Task { @MainActor [weak view] in
            if compiledRules == nil {
                compiledRules = try? await WKContentRuleListStore.default()?.compileContentRuleList(
                    forIdentifier: "pcode-page", encodedContentRuleList: rules)
            }
            guard let view else { return }
            guard let compiledRules else { return failed() }
            view.configuration.userContentController.add(compiledRules)
            view.load(URLRequest(url: address))
        }
    }

    /// A policy has no say over WebRTC, which can reach any address.
    private static let withoutPeers = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel'])
            Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false });
        """

    /// Notes a library that didn't load, so a picture taken offline isn't kept. One the policy
    /// refused will never load, so it doesn't count.
    private static let watchingLibraries = """
        window.missingLibrary = false;
        addEventListener('error', event => {
            const from = event.target?.src || event.target?.href;
            if (from && \(libraryHosts).some(host => from.startsWith('https://' + host + '/'))) window.missingLibrary = true;
        }, true);
        """

    @MainActor fileprivate static func configuration(serving page: Data) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(Server(page), forURLScheme: scheme)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.addUserScript(WKUserScript(
            source: withoutPeers, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        configuration.userContentController.addUserScript(WKUserScript(
            source: watchingLibraries, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        return configuration
    }

    /// Whether the page may go there by itself: only to itself, or a frame it wrote.
    @MainActor fileprivate static func allows(_ action: WKNavigationAction) -> Bool {
        guard !action.shouldPerformDownload, let url = action.request.url else { return false }
        if url.scheme == scheme { return url.host == address.host && url.path == address.path }
        return url.scheme == "about" && action.targetFrame?.isMainFrame == false
    }

    /// Answers for the page's address, and nothing else.
    private final class Server: NSObject, WKURLSchemeHandler {
        private let page: Data

        init(_ page: Data) { self.page = page }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, url.host == address.host, url.path == address.path else {
                return task.didFailWithError(URLError(.fileDoesNotExist))
            }
            // Without a charset of its own a page would be read as Latin-1.
            let type = String(data: page, encoding: .utf8) == nil ? "text/html" : "text/html; charset=utf-8"
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": type, "Content-Security-Policy": policy,
            ])!)
            task.didReceive(page)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    // MARK: Its picture

    private static let drawing = DispatchQueue(label: "pcode.page-pictures", qos: .userInitiated)

    static let pictures = PictureStore(
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "pcode", isDirectory: true)
            .appendingPathComponent("page-pictures", isDirectory: true))

    /// Pages missing a library, or too slow: what there was of them, so scrolling past doesn't
    /// spend seconds on each again. Only used on `drawing`.
    nonisolated(unsafe) private static var unfinished: [String: (picture: CGImage?, at: Date)] = [:]
    private static let secondsUntilRetry: TimeInterval = 120

    /// How the page looks once it has settled: kept from before, or drawn now, one page at a
    /// time. Holds a background thread until then; never call it on the main one.
    static func picture(of file: URL, store: PictureStore = pictures) -> CGImage? {
        guard !Thread.isMainThread else { return nil }
        return drawing.sync {
            // Named before the file is read: it may be written again while the page draws.
            let isDark = isDark
            guard let name = store.name(of: file, isDark: isDark) else { return nil }
            if let kept = store.picture(named: name) { return kept }
            if let tried = unfinished[name], -tried.at.timeIntervalSinceNow < secondsUntilRetry { return tried.picture }
            guard let page = MarkdownImage.pageData(file) else { return nil }
            let box = Box(), isDone = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                PageCamera.shoot(page) { picture, isFinal in
                    box.picture = picture
                    box.isFinal = isFinal
                    isDone.signal()
                }
            }
            isDone.wait()
            if box.isFinal, let picture = box.picture, store.name(of: file, isDark: isDark) == name {
                store.keep(picture, named: name)
            } else {
                if unfinished.count >= 20 { unfinished.removeAll() }
                unfinished[name] = (box.picture, Date())
            }
            return box.picture
        }
    }

    /// The picture if there is one already, for places too small to be worth drawing it.
    static func keptPicture(of file: URL) -> CGImage? {
        Thread.isMainThread ? nil : pictures.name(of: file, isDark: isDark).flatMap(pictures.picture(named:))
    }

    /// Off the main thread only.
    private static var isDark: Bool {
        DispatchQueue.main.sync { NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    }

    private final class Box: @unchecked Sendable {
        var picture: CGImage?
        var isFinal = false
    }

    /// Pictures on disk, so an old answer looks as it did when a CDN is gone, and scrolling back
    /// doesn't run the page again.
    struct PictureStore: @unchecked Sendable {
        static let most = 200
        private let folder: URL?

        init(_ folder: URL?) { self.folder = folder }

        /// What the page's picture is kept as, which changes with the file.
        func name(of file: URL, isDark: Bool) -> String? {
            // Not `resourceValues`, which a URL remembers after the file has changed.
            guard let values = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let changed = values[.modificationDate] as? Date, let size = values[.size] as? Int else { return nil }
            let key = "2|\(file.path)|\(changed.timeIntervalSince1970)|\(size)|\(isDark)"
            return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".png"
        }

        func picture(named name: String) -> CGImage? {
            guard let place = folder?.appendingPathComponent(name),
                  let source = CGImageSourceCreateWithURL(place as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }

        func keep(_ picture: CGImage, named name: String) {
            guard let folder, let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])
            else { return }
            try? FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? png.write(to: folder.appendingPathComponent(name), options: .atomic)
            prune(folder)
        }

        private func prune(_ folder: URL) {
            let made = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            guard made.count > Self.most else { return }
            let byAge = made.map { file in
                (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
            }.sorted { $0.1 < $1.1 }
            for (file, _) in byAge.prefix(made.count - Self.most) { try? FileManager.default.removeItem(at: file) }
        }
    }

    // MARK: Links

    /// The page a link opens: an HTML file, unless the link names a line of it.
    static func linked(by url: URL) -> URL? {
        guard url.isFileURL, let target = ExternalEditor.inspectorFileTarget(for: url), target.startLine == nil
        else { return nil }
        let file = URL(fileURLWithPath: target.path)
        return isPage(file) && MarkdownImage.isPageFile(file) ? file : nil
    }

    /// Follow a link to a page. One git tracks is the project's own source, so it opens as that;
    /// any other is something the agent made to be looked at.
    @MainActor static func follow(_ file: URL, from view: NSView?, source: @escaping () -> Void) {
        Task { @MainActor [weak view] in
            let isSource = await Task.detached { isTracked(file) }.value
            if isSource || !show(file, from: view, source: source) { source() }
        }
    }

    /// Where a page shows when what was clicked is SwiftUI, which has no view to name.
    @MainActor static var frontView: NSView? {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.orderedWindows.first { $0.windowController is WorkspaceController }
        return window?.contentView
    }

    @MainActor static func show(_ file: URL, from view: NSView?, source: (() -> Void)?) -> Bool {
        guard let view else { return false }
        return WorkspacePreview.showMedia([file], at: 0, source: source.map { source in { _ in source() } }, from: view)
    }

    static func isTracked(_ file: URL) -> Bool {
        // By its real path: git refuses one that goes through a symbolic link.
        let file = file.resolvingSymlinksInPath()
        return ForkWorkspaceProbe.runGit(
            ["ls-files", "--error-unmatch", "--", file.lastPathComponent],
            in: file.deletingLastPathComponent().path).status == 0
    }

    /// Where the page has everything a website has. Not whatever app opens HTML files, which
    /// may be an editor.
    @MainActor static func openInBrowser(_ file: URL) {
        guard let browser = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) else {
            NSWorkspace.shared.open(file)
            return
        }
        NSWorkspace.shared.open([file], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Takes one page's picture. WebKit stops animations in a page nobody can see, and a chart or a
/// title that fades in would be missing, so the page gets a window on screen that is clear and
/// lets clicks through.
@MainActor private final class PageCamera: NSObject, WKNavigationDelegate {
    /// Load this long at most, then take what is there: one slow library may not matter.
    private static let secondsToLoad: TimeInterval = 8
    /// For what scripts draw and animate after loading.
    private static let secondsToSettle: TimeInterval = 1.3
    /// A page whose script never ends would never answer.
    private static let secondsAllowed: TimeInterval = 14

    private static var working: Set<PageCamera> = []

    private let view: WKWebView
    private let window: NSPanel
    private var done: ((CGImage?, Bool) -> Void)?
    private var isSettling = false
    private var hasLoaded = false

    /// `done` gets the picture, and whether it is worth keeping.
    static func shoot(_ page: Data, done: @escaping (CGImage?, Bool) -> Void) {
        working.insert(PageCamera(page, done: done))
    }

    private init(_ page: Data, done: @escaping (CGImage?, Bool) -> Void) {
        let frame = CGRect(origin: NSScreen.main?.frame.origin ?? .zero, size: WebPage.namedSize(in: page) ?? WebPage.size)
        view = WKWebView(frame: CGRect(origin: .zero, size: frame.size), configuration: WebPage.configuration(serving: page))
        window = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.done = done
        super.init()
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.canHide = false
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = true
        window.animationBehavior = .none
        // Above the others, since a page behind another window isn't seen either.
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.setAccessibilityElement(false)
        window.contentView = view
        window.orderFrontRegardless()
        view.navigationDelegate = self
        WebPage.load(in: view) { [weak self] in self?.finish(nil, isFinal: false) }
        after(Self.secondsToLoad) { $0.settle() }
        after(Self.secondsAllowed) { $0.finish(nil, isFinal: false) }
    }

    private func after(_ seconds: TimeInterval, _ body: @escaping (PageCamera) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self.map(body) }
    }

    private func settle() {
        guard !isSettling else { return }
        isSettling = true
        after(Self.secondsToSettle) { $0.take() }
    }

    private func take() {
        guard done != nil else { return }
        let wasSeen = window.occlusionState.contains(.visible)
        view.evaluateJavaScript("window.missingLibrary", in: nil, in: .defaultClient) { [weak self] answer in
            guard let self, done != nil else { return }
            let isWhole = (try? answer.get()) as? Bool == false
            view.takeSnapshot(with: nil) { [weak self] image, _ in
                guard let self else { return }
                let picture = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                finish(picture, isFinal: wasSeen && isWhole && hasLoaded)
            }
        }
    }

    private func finish(_ picture: CGImage?, isFinal: Bool) {
        guard let done else { return }
        self.done = nil
        view.navigationDelegate = nil
        view.stopLoading()
        window.orderOut(nil)
        window.contentView = nil
        Self.working.remove(self)
        done(picture, isFinal)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasLoaded = true
        settle()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(nil, isFinal: false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(nil, isFinal: false) }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(WebPage.allows(action) ? .allow : .cancel)
    }
}

/// The working page, in the large view. Its links ask before they open in the browser, since an
/// address can carry what is in the page.
final class WebPageView: WKWebView, WKNavigationDelegate, WKUIDelegate {
    /// The page used too much memory, or its process crashed.
    var onStop: () -> Void = {}
    /// The reader clicked or typed since the page last asked to open a link. A script can click
    /// one too, and WebKit reports that the same way.
    private var hasInput = false
    /// Dialogs the page may still open, so one that never stops asking can't trap the reader.
    private var dialogsLeft = 20

    /// The window the page asks for, if it does.
    let namedSize: CGSize?

    init(_ page: Data) {
        namedSize = WebPage.namedSize(in: page)
        super.init(frame: .zero, configuration: WebPage.configuration(serving: page))
        navigationDelegate = self
        uiDelegate = self
        allowsMagnification = true
        WebPage.load(in: self) { [weak self] in self?.onStop() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Whether the page has the keyboard.
    var isFocused: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    func close() {
        stopLoading()
        navigationDelegate = nil
        uiDelegate = nil
    }

    override func mouseDown(with event: NSEvent) {
        hasInput = true
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        hasInput = true
        super.keyDown(with: event)
    }

    // MARK: Leaving the page

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let isAllowed = WebPage.allows(action)
        decisionHandler(isAllowed ? .allow : .cancel)
        if !isAllowed, action.navigationType == .linkActivated { offer(action.request.url) }
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        offer(action.request.url)
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onStop() }

    private func offer(_ url: URL?) {
        guard hasInput, let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host else { return }
        hasInput = false
        let alert = NSAlert()
        alert.messageText = "Open \(host) in your browser?"
        let address = url.absoluteString
        alert.informativeText = address.count > 300 ? "\(address.prefix(300))… (\(address.count) characters)" : address
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        show(alert) { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(url) } }
    }

    // MARK: The page's own dialogs

    /// WebKit needs an answer every time, or the page waits for ever.
    private func show(_ alert: NSAlert, then: @escaping (NSApplication.ModalResponse) -> Void) {
        guard dialogsLeft > 0, let window else { return then(.cancel) }
        dialogsLeft -= 1
        alert.beginSheetModal(for: window, completionHandler: then)
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        show(alert) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        show(alert) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: defaultText ?? "")
        field.frame = CGRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        show(alert) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }
}
