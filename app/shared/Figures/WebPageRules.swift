import WebKit

/// An HTML file an agent made, shown as a page. Its scripts run, but it can only load from the
/// CDNs libraries come from: a page draws itself in an answer before anyone chose to open it, so
/// it must not send out what is in it, or reach this Mac's files and servers.
///
/// These rules are the same in both apps, which show pages in their own ways.
enum WebPage {
    /// Public hosts of libraries, styles and fonts, and the one way out left to a page. Some serve
    /// anyone's packages, and jsDelivr publishes how often each file is fetched, so a hostile page
    /// could slowly spell something out in what it asks for. Closing that would mean no libraries.
    static let libraryHosts = [
        "cdn.jsdelivr.net", "unpkg.com", "cdnjs.cloudflare.com", "cdn.tailwindcss.com",
        "fonts.googleapis.com", "fonts.gstatic.com",
    ]

    // MARK: The app's colours

    /// What the app draws its text and diagrams in now, as `#rrggbb` by `ThemedDrawing.colorNames`,
    /// and `background`. Set by each app, the same for all its sessions.
    @MainActor static var colors: [String: String] = [:] {
        didSet { if colors != oldValue { NotificationCenter.default.post(name: colorsChanged, object: nil) } }
    }
    static let colorsChanged = Notification.Name("pcode.page-colors")

    /// Gives a page the colours as `var(--pcode-text)` and so on. One that names none is
    /// untouched, and one opened in a browser needs a fallback of its own.
    @MainActor static var colorStyle: String {
        colors.sorted { $0.key < $1.key }
            .map { "document.documentElement.style.setProperty('--pcode-\($0.key)', '\($0.value)');" }.joined()
    }

    // MARK: The rules

    /// The page's own address. WebKit applies the policy below from the response's headers, so
    /// it holds from the first byte, whatever the page says in its own `<meta>`.
    static let scheme = "pcode-page"
    static let address = URL(string: "\(scheme)://page/")!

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
    @MainActor static func load(in view: WKWebView, failed: @escaping @MainActor () -> Void) {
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

    @MainActor static func configuration(serving page: Data) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(Server(page), forURLScheme: scheme)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.addUserScript(WKUserScript(
            source: withoutPeers, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        configuration.userContentController.addUserScript(WKUserScript(
            source: watchingLibraries, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.addUserScript(WKUserScript(
            source: colorStyle, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        return configuration
    }

    /// Whether the page may go there by itself: only to itself, or a frame it wrote.
    @MainActor static func allows(_ action: WKNavigationAction) -> Bool {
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
}
