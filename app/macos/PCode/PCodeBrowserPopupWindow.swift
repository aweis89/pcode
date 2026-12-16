import AppKit
import SwiftUI
import WebKit

/// Observable state for a browser popup window's compact toolbar and inline error banner.
@MainActor
final class PCodeBrowserPopupState: ObservableObject {
    @Published var url: URL?
    @Published var title: String = ""
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var loadError: String?
    @Published var failedURL: URL?
    @Published var passkeyFallbackPrompt: PCodeBrowserPasskey.Prompt?

    var displayAddress: String {
        guard let url else { return isLoading ? "Loading…" : "" }
        if url.scheme?.lowercased() == "about" {
            return isLoading ? "Loading…" : ""
        }
        if let host = url.host, !host.isEmpty {
            let path = url.path
            if path.isEmpty || path == "/" {
                return host
            }
            return host + path
        }
        return url.absoluteString
    }

    var windowTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = url?.host, !host.isEmpty { return host }
        return "Browser Popup"
    }

    var isSecure: Bool {
        url?.scheme?.lowercased() == "https"
    }

    /// URL suitable for "Open in Default Browser". While showing a load failure, prefers the
    /// URL that failed so the banner's button opens the page that broke rather than the prior one.
    var externalBrowserURL: URL? {
        let candidates = loadError != nil ? [failedURL, url] : [url, failedURL]
        for candidate in candidates {
            if let candidate, let scheme = candidate.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return candidate
            }
        }
        return nil
    }
}

/// Compact chrome hosted around a popup `WKWebView`: navigation controls, read-only origin/URL
/// pill, "Open in Default Browser" escape hatch, and an inline error banner so a failed OAuth/SSO
/// load never leaves the user staring at a silent blank window.
private struct PCodeBrowserPopupView: View {
    @ObservedObject var state: PCodeBrowserPopupState
    let webView: WKWebView
    let onOpenInBrowser: (URL) -> Void
    let onOpenInSafari: (PCodeBrowserPasskey.Prompt) -> Bool

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let message = state.loadError {
                errorBanner(message)
                Divider()
            }
            if let prompt = state.passkeyFallbackPrompt {
                passkeyBanner(prompt)
                Divider()
            }
            PCodePopupWebViewHost(webView: webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button {
                webView.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!state.canGoBack)
            .help("Back")

            Button {
                webView.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!state.canGoForward)
            .help("Forward")

            Button {
                if state.isLoading {
                    webView.stopLoading()
                } else if let failed = state.failedURL, state.url == nil || state.url?.scheme?.lowercased() == "about" {
                    state.loadError = nil
                    webView.load(URLRequest(url: failed))
                } else {
                    state.loadError = nil
                    webView.reload()
                }
            } label: {
                Image(systemName: state.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(state.isLoading ? "Stop loading" : "Reload")

            HStack(spacing: 5) {
                if state.isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 11, height: 11)
                } else if state.isSecure {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
                Text(state.displayAddress)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            if let externalURL = state.externalBrowserURL {
                Button {
                    onOpenInBrowser(externalURL)
                } label: {
                    Image(systemName: "safari")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in default browser")
                .accessibilityLabel("Open in default browser")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry") {
                state.loadError = nil
                if let failed = state.failedURL {
                    webView.load(URLRequest(url: failed))
                } else {
                    webView.reload()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let externalURL = state.externalBrowserURL {
                Button("Open in Browser") {
                    onOpenInBrowser(externalURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.10))
    }

    private func passkeyBanner(_ prompt: PCodeBrowserPasskey.Prompt) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "person.badge.key.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text(prompt.message)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Open in Safari") {
                if onOpenInSafari(prompt) {
                    state.passkeyFallbackPrompt = nil
                } else {
                    NSSound.beep()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            Button {
                state.passkeyFallbackPrompt = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss passkey notice")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05))
    }
}

/// Hosts the popup's `WKWebView` directly inside SwiftUI without recreating it on state updates.
private struct PCodePopupWebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attach(webView, to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container, webView.fullscreenState == .notInFullscreen {
            attach(webView, to: container)
        }
    }

    private func attach(_ webView: WKWebView, to container: NSView) {
        for subview in container.subviews where subview !== webView {
            subview.removeFromSuperview()
        }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

/// Owns a browser popup's `NSWindow`, `WKWebView`, navigation delegate, KVO state sync, and
/// close observer so `PCodeBrowserTab` tracks every popup cleanly regardless of its view hierarchy.
@MainActor
final class PCodeBrowserPopupWindow {
    static let defaultWidth: CGFloat = 540
    static let defaultHeight: CGFloat = 680
    static let minWidth: CGFloat = 360
    static let minHeight: CGFloat = 320

    let window: NSWindow
    let webView: WKWebView
    let state = PCodeBrowserPopupState()
    /// True if this popup was opened while the agent was acting or from an agent-committed page.
    let openedByAgent: Bool
    /// True if an agent action navigated this popup's main frame.
    var committedPageByAgent = false
    /// Whether this popup should be treated as agent-associated for media grants and downloads.
    var isAgentAssociated: Bool { openedByAgent || committedPageByAgent }
    private(set) var gate: NSObject?
    /// True once an http(s) document has committed in this popup. A pure redirect popup that
    /// hands off to an external app (`slack://`, `com.okta.authenticator://`) before committing
    /// any page stays `false` and can close itself automatically once the handoff completes.
    var hasCommittedWebPage = false

    private final class WeakBox {
        weak var popup: PCodeBrowserPopupWindow?
        init(_ popup: PCodeBrowserPopupWindow) { self.popup = popup }
    }
    private static var openByWindow: [ObjectIdentifier: WeakBox] = [:]

    /// Looks up the live popup owning `window` (for `File > Print Page…` validation & dispatch).
    static func popup(for window: NSWindow) -> PCodeBrowserPopupWindow? {
        openByWindow = openByWindow.filter { $0.value.popup != nil }
        return openByWindow[ObjectIdentifier(window)]?.popup
    }

    private var observations: [NSKeyValueObservation] = []
    private nonisolated(unsafe) var closeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var keyMonitor: Any?
    private var passkeyMessageProxy: PasskeyMessageProxy?
    private var documentSerial = 0
    private var committedURL: URL?
    private var passkeyOfferedPageKeys: Set<String> = []
    private let onPrintHandler: (WKWebView) -> Bool
    private let isPasskeySuppressed: (Bool) -> Bool

    var canPrint: Bool {
        guard window.attachedSheet == nil, let url = webView.url else { return false }
        return url.absoluteString != "about:blank"
    }

    @discardableResult
    func printPage() -> Bool {
        guard canPrint else { return false }
        return onPrintHandler(webView)
    }

    init(
        configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures,
        openerWindow: NSWindow?,
        uiDelegate: WKUIDelegate,
        openedByAgent: Bool = false,
        inspectable: Bool = true,
        makeGate: (PCodeBrowserPopupWindow) -> (NSObject & WKNavigationDelegate),
        onOpenInBrowser: @escaping (URL) -> Void,
        onOpenInSafari: @escaping (URL) -> Bool = { PCodeBrowserPasskey.openInSafari($0) },
        onPrint: @escaping (WKWebView) -> Bool = { _ in false },
        isPasskeySuppressed: @escaping (Bool) -> Bool = { _ in false },
        onClose: @escaping (PCodeBrowserPopupWindow) -> Void
    ) {
        self.openedByAgent = openedByAgent
        self.onPrintHandler = onPrint
        self.isPasskeySuppressed = isPasskeySuppressed
        let screen = openerWindow?.screen ?? NSScreen.main
        let size = Self.resolvedSize(for: windowFeatures, visibleFrame: screen?.visibleFrame)
        configuration.preferences.isElementFullscreenEnabled = true
        PCodeBrowserTab.enablePictureInPicture(on: configuration.preferences)
        PCodeBrowserTab.enableScreenCapture(on: configuration.preferences)
        configuration.userContentController.addUserScript(WKUserScript(
            source: PCodeBrowserPasskey.scriptJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
        let webView = PCodeBrowserWebView(
            frame: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            configuration: configuration
        )
        PCodeBrowserHumanInputTracker.shared.installIfNeeded()
        webView.uiDelegate = uiDelegate
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = inspectable
        self.webView = webView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Browser Popup"
        window.minSize = NSSize(width: Self.minWidth, height: Self.minHeight)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        if openerWindow?.styleMask.contains(.fullScreen) == true {
            window.collectionBehavior.insert(.fullScreenAuxiliary)
        }
        self.window = window

        let realGate = makeGate(self)
        self.gate = realGate
        webView.navigationDelegate = realGate

        let rootView = PCodeBrowserPopupView(
            state: state,
            webView: webView,
            onOpenInBrowser: onOpenInBrowser,
            onOpenInSafari: { [weak self] prompt in
                guard let self, self.state.passkeyFallbackPrompt == prompt,
                      let url = prompt.destination(currentURL: self.webView.url, loading: self.webView.isLoading,
                                                   suppressed: self.isPasskeySuppressed(self.isAgentAssociated)) else { return false }
                return onOpenInSafari(url)
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        window.contentView = hostingView

        let passkeyProxy = PasskeyMessageProxy { [weak self] message in
            MainActor.assumeIsolated {
                self?.handlePasskeyMessage(message)
            }
        }
        self.passkeyMessageProxy = passkeyProxy
        configuration.userContentController.removeScriptMessageHandler(forName: PCodeBrowserPasskey.messageHandlerName)
        configuration.userContentController.add(passkeyProxy, name: PCodeBrowserPasskey.messageHandlerName)

        Self.openByWindow[ObjectIdentifier(window)] = WeakBox(self)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  PCodeBrowserShortcut.match(event) == .print,
                  self.window.attachedSheet == nil
            else { return event }
            let handled = MainActor.assumeIsolated { onPrint(self.webView) }
            if !handled { NSSound.beep() }
            return nil
        }

        Self.position(window, relativeTo: openerWindow)
        startObserving()

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.removeWindowMonitors()
                onClose(self)
            }
        }
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    private func removeWindowMonitors() {
        Self.openByWindow.removeValue(forKey: ObjectIdentifier(window))
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let observer = closeObserver {
            NotificationCenter.default.removeObserver(observer)
            closeObserver = nil
        }
    }

    static func resolvedSize(for features: WKWindowFeatures, visibleFrame: NSRect? = nil) -> NSSize {
        let maxWidth = visibleFrame.map { max($0.width, minWidth) } ?? 1600
        let maxHeight = visibleFrame.map { max($0.height, minHeight) } ?? 1000
        let rawWidth = features.width?.doubleValue ?? 0
        let rawHeight = features.height?.doubleValue ?? 0
        let width: CGFloat = (rawWidth.isFinite && rawWidth > 0)
            ? min(max(CGFloat(rawWidth), minWidth), maxWidth)
            : min(defaultWidth, maxWidth)
        let height: CGFloat = (rawHeight.isFinite && rawHeight > 0)
            ? min(max(CGFloat(rawHeight), minHeight), maxHeight)
            : min(defaultHeight, maxHeight)
        return NSSize(width: width, height: height)
    }

    private static func position(_ window: NSWindow, relativeTo openerWindow: NSWindow?) {
        if let screen = openerWindow?.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            // WebKit requests a content size. Include AppKit's title bar when
            // fitting a sign-in popup to the visible screen.
            let width = min(window.frame.width, visible.width)
            let height = min(window.frame.height, visible.height)
            window.setFrame(NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                                   width: width, height: height), display: false)
        } else {
            window.center()
        }
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    func recordCommit(url: URL?) {
        documentSerial += 1
        committedURL = url
        state.loadError = nil
        state.failedURL = nil
        state.passkeyFallbackPrompt = nil
        passkeyOfferedPageKeys.removeAll()
        if let scheme = url?.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            hasCommittedWebPage = true
        }
        syncState()
    }

    private func handlePasskeyMessage(_ message: WKScriptMessage) {
        guard message.webView === webView,
              !isPasskeySuppressed(isAgentAssociated)
        else { return }
        let origin = message.frameInfo.securityOrigin
        guard PCodeBrowserPasskey.isSecureContext(scheme: origin.protocol, host: origin.host),
              let event = PCodeBrowserPasskey.FailureEvent(body: message.body),
              let pageURL = PCodeBrowserPasskey.resolvedPageURL(committed: committedURL, live: webView.url),
              let key = PCodeBrowserPasskey.shouldOfferSafariFallback(
                  for: event,
                  pageURL: pageURL,
                  documentSerial: documentSerial,
                  offeredPageKeys: passkeyOfferedPageKeys
              )
        else { return }
        if passkeyOfferedPageKeys.count >= PCodeBrowserPasskey.maxOfferedPageKeys {
            passkeyOfferedPageKeys.removeAll()
        }
        passkeyOfferedPageKeys.insert(key)
        state.passkeyFallbackPrompt = PCodeBrowserPasskey.Prompt(url: pageURL, operation: event.operation)
    }

    func recordFailure(_ error: Error, failingURL: URL? = nil) {
        let nsError = error as NSError
        // Cancelled loads and policy-interrupted loads (such as external app handoffs) aren't errors.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        state.failedURL = failingURL ?? (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        state.loadError = error.localizedDescription
        syncState()
    }

    func recordContentProcessTerminated() {
        state.failedURL = webView.url
        state.loadError = "The page's web process terminated unexpectedly."
        syncState()
    }

    func showMessage(_ message: String) {
        state.loadError = message
    }

    func teardown(closeWindow: Bool) {
        removeWindowMonitors()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: PCodeBrowserPasskey.messageHandlerName
        )
        passkeyMessageProxy = nil
        state.passkeyFallbackPrompt = nil
        passkeyOfferedPageKeys.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.closeAllMediaPresentations(completionHandler: nil)
        if closeWindow {
            window.close()
        }
    }

    private final class PasskeyMessageProxy: NSObject, WKScriptMessageHandler {
        private let onMessage: (WKScriptMessage) -> Void
        init(onMessage: @escaping (WKScriptMessage) -> Void) { self.onMessage = onMessage }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            onMessage(message)
        }
    }

    private func startObserving() {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncState() }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncState() }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncState() }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncState() }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncState() }
            },
        ]
        syncState()
    }

    func syncState() {
        state.url = webView.url
        state.title = webView.title ?? ""
        state.isLoading = webView.isLoading
        state.canGoBack = webView.canGoBack
        state.canGoForward = webView.canGoForward
        let nextTitle = state.windowTitle
        if window.title != nextTitle {
            window.title = nextTitle
        }
        if let prompt = state.passkeyFallbackPrompt, !webView.isLoading {
            let liveURL = PCodeBrowserPasskey.resolvedPageURL(committed: committedURL, live: webView.url)
            if PCodeBrowserPasskey.shouldDismissPrompt(prompt, currentURL: liveURL) {
                state.passkeyFallbackPrompt = nil
            }
        }
    }
}
