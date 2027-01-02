import SwiftUI
import WebKit

/// An HTML file an agent made, over everything else.
struct PageSheet: View {
    let title: String
    let file: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WorkingPage(file: file)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// An HTML file an agent made, as a working page. What it may do is the same as on the Mac
/// (`WebPageRules.swift`): it can load libraries, and reach nothing else.
struct WorkingPage: View {
    let file: URL
    /// The page's own, where what is around it has another.
    var pageScheme: ColorScheme?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    /// Counts up to load it afresh.
    @State private var attempt = 0
    @State private var hasStopped = false
    @State private var link: URL?

    var body: some View {
        Group {
            if hasStopped {
                ContentUnavailableView {
                    Label("This page stopped", systemImage: "macwindow")
                } actions: {
                    Button("Reload") {
                        attempt += 1
                        hasStopped = false
                    }
                }
            } else {
                PageView(file: file, onStop: { hasStopped = true }, onLink: { link = $0 })
                    .id(attempt)
                    .environment(\.colorScheme, pageScheme ?? scheme)
            }
        }
        .alert(
            "Open \(link?.host() ?? "") in your browser?",
            isPresented: Binding { link != nil } set: { if !$0 { link = nil } },
            presenting: link
        ) { link in
            Button("Open") { openURL(link) }
            Button("Cancel", role: .cancel) {}
        } message: { link in
            let address = link.absoluteString
            Text(address.count > 300 ? "\(address.prefix(300))… (\(address.count) characters)" : address)
        }
    }
}

private struct PageView: UIViewRepresentable {
    let file: URL
    let onStop: () -> Void
    let onLink: (URL) -> Void

    func makeUIView(context: Context) -> PageWebView {
        let isDark = context.environment.colorScheme == .dark
        WebPage.colors = ThemedDrawing.phoneColors(isDark: isDark)
            .merging(["background": isDark ? "#000000" : "#ffffff"]) { $1 }
        let view = PageWebView((try? Data(contentsOf: file, options: .mappedIfSafe)) ?? Data())
        view.onStop = onStop
        view.onLink = onLink
        return view
    }

    func updateUIView(_ view: PageWebView, context: Context) {}

    static func dismantleUIView(_ view: PageWebView, coordinator: ()) { view.close() }
}

final class PageWebView: WKWebView, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
    /// The page used too much memory, or its process crashed.
    var onStop: () -> Void = {}
    /// The reader tapped a link out of the page. Its address can carry what is in the page, so
    /// ask before it opens.
    var onLink: (URL) -> Void = { _ in }
    /// The reader touched the page since it last asked to open a link. A script can click one
    /// too, and WebKit reports that the same way.
    private var hasInput = false

    init(_ page: Data) {
        let configuration = WebPage.configuration(serving: page)
        configuration.allowsInlineMediaPlayback = true
        super.init(frame: .zero, configuration: configuration)
        // Holding a link would load where it leads, outside the page's rules.
        allowsLinkPreview = false
        navigationDelegate = self
        uiDelegate = self
        let touch = UILongPressGestureRecognizer(target: self, action: #selector(touched))
        touch.minimumPressDuration = 0
        touch.cancelsTouchesInView = false
        touch.delegate = self
        addGestureRecognizer(touch)
        WebPage.load(in: self) { [weak self] in self?.onStop() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func close() {
        stopLoading()
        navigationDelegate = nil
        uiDelegate = nil
    }

    @objc private func touched() { hasInput = true }

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }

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
        guard hasInput, let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else { return }
        hasInput = false
        onLink(url)
    }
}
