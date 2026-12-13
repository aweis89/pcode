import AppKit
import SwiftUI
import WebKit

/// Reader mode: the page's main article, cleaned up and shown in a script-free web view.
struct PCodeBrowserReaderArticle: Equatable {
    /// Longest article HTML kept; longer pages are not offered in reader mode.
    static let maxHTMLLength = 2_000_000
    /// Pages with less article text than this don't have an article to show.
    static let minTextLength = 200

    let url: URL
    let title: String
    let byline: String
    let siteName: String
    let html: String

    /// From the extraction script's result; nil when the page has no usable article.
    init?(_ result: [String: Any], url: URL) {
        guard let html = result["html"] as? String, !html.isEmpty, html.count <= Self.maxHTMLLength,
              ((result["textLength"] as? NSNumber)?.intValue ?? 0) >= Self.minTextLength
        else { return nil }
        self.init(
            url: url,
            title: (result["title"] as? String) ?? "",
            byline: (result["byline"] as? String) ?? "",
            siteName: (result["siteName"] as? String) ?? "",
            html: html
        )
    }

    init(url: URL, title: String, byline: String, siteName: String, html: String) {
        self.url = url
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.byline = byline.trimmingCharacters(in: .whitespacesAndNewlines)
        self.siteName = siteName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.html = html
    }

    /// Whether `url` only points at a fragment of the article at `page`.
    static func isAnchor(_ url: URL, in page: URL) -> Bool {
        guard url.fragment != nil,
              var link = URLComponents(url: url, resolvingAgainstBaseURL: false),
              var base = URLComponents(url: page, resolvingAgainstBaseURL: false)
        else { return false }
        link.fragment = nil
        base.fragment = nil
        return link == base
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// The reader document. Its CSP forbids every script (inline handlers included) and any
    /// fetch beyond images and media, on top of the extraction's own sanitizing.
    var document: String {
        let meta = [siteName.isEmpty ? url.host ?? "" : siteName, byline].filter { !$0.isEmpty }
        return """
            <!doctype html>
            <html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src * data: blob:; media-src *; style-src 'unsafe-inline'; font-src 'none'; form-action 'none'">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="color-scheme" content="light dark">
            <title>\(Self.escape(title))</title>
            <style>\(Self.css)</style></head>
            <body><article>
            <p class="pcode-meta">\(meta.map(Self.escape).joined(separator: " · "))</p>
            <h1 class="pcode-title">\(Self.escape(title))</h1>
            \(html)
            </article></body></html>
            """
    }

    private static let css = """
        :root { color-scheme: light dark; }
        body { margin: 0; padding: 32px 24px 64px; font: 17px/1.6 -apple-system, "New York", Georgia, serif;
               color: #1d1d1f; background: #fbfbf8; }
        @media (prefers-color-scheme: dark) { body { color: #e6e6e6; background: #1e1e1e; } a { color: #6cb4ff; } }
        article { max-width: 680px; margin: 0 auto; }
        .pcode-meta { font: 13px -apple-system, sans-serif; opacity: .6; margin: 0 0 4px; }
        .pcode-title { font: 700 30px/1.25 -apple-system, sans-serif; margin: 0 0 24px; }
        img, video, figure { max-width: 100%; height: auto; }
        figure { margin: 24px 0; } figcaption { font-size: 13px; opacity: .7; }
        pre, code { font: 14px ui-monospace, Menlo, monospace; }
        pre { overflow-x: auto; padding: 12px; border-radius: 6px; background: rgba(127,127,127,.12); }
        blockquote { margin: 16px 0; padding-left: 16px; border-left: 3px solid rgba(127,127,127,.4); opacity: .9; }
        table { border-collapse: collapse; max-width: 100%; display: block; overflow-x: auto; }
        td, th { border: 1px solid rgba(127,127,127,.3); padding: 4px 8px; }
        """

    /// Function body for `PCodeBrowserSelection.run`: picks the densest article-like element,
    /// clones it, strips active and chrome content, and makes URLs absolute.
    static let extractJS = """
        const textOf = (el) => (el.innerText || '').trim();
        const score = (el) => {
          const text = textOf(el).length;
          let linkText = 0;
          for (const a of el.querySelectorAll('a')) linkText += textOf(a).length;
          return text - linkText * 1.5 + el.querySelectorAll('p').length * 40;
        };
        let best = null, bestScore = 0;
        for (const el of document.querySelectorAll('article, main, [role="main"], [itemprop="articleBody"], .post-content, .entry-content, .article-body, #content')) {
          const s = score(el);
          if (s > bestScore) { best = el; bestScore = s; }
        }
        if (!best) {
          const byParent = new Map();
          for (const p of document.querySelectorAll('p')) {
            const parent = p.parentElement;
            if (parent) byParent.set(parent, (byParent.get(parent) || 0) + textOf(p).length);
          }
          for (const [el, n] of byParent) if (n > bestScore) { best = el; bestScore = n; }
        }
        if (!best) return null;
        const clone = best.cloneNode(true);
        clone.querySelectorAll('script, style, noscript, iframe, frame, frameset, object, embed, applet, form, input, button, select, textarea, nav, aside, footer, svg, canvas, link, meta, base, template, dialog, portal, [hidden], [aria-hidden="true"], [role="navigation"], [role="complementary"]').forEach((n) => n.remove());
        for (const el of clone.querySelectorAll('*')) {
          if (el.tagName === 'IMG') {
            const lazy = el.getAttribute('data-src') || el.getAttribute('data-original');
            if (lazy && !el.getAttribute('src')) el.setAttribute('src', lazy);
          }
          for (const attr of [...el.attributes]) {
            const name = attr.name.toLowerCase();
            if (!['href', 'src', 'alt', 'title', 'colspan', 'rowspan', 'datetime', 'cite', 'controls', 'poster'].includes(name)) {
              el.removeAttribute(attr.name);
              continue;
            }
            if (['href', 'src', 'cite', 'poster'].includes(name)) {
              let abs = '';
              try { abs = new URL(attr.value, document.baseURI).href; } catch (e) {}
              if (/^(https?:|data:image\\/)/i.test(abs)) el.setAttribute(attr.name, abs);
              else el.removeAttribute(attr.name);
            }
          }
        }
        const meta = (sel) => { const m = document.querySelector(sel); return m ? (m.getAttribute('content') || '') : ''; };
        return {
          title: meta('meta[property="og:title"]') || document.title || '',
          byline: meta('meta[name="author"]'),
          siteName: meta('meta[property="og:site_name"]'),
          html: clone.innerHTML,
          textLength: textOf(best).length,
        };
        """
}

/// Shows a reader article. Scripts are off; a clicked link loads in the tab and leaves reader mode.
struct PCodeBrowserReaderView: NSViewRepresentable {
    let article: PCodeBrowserReaderArticle
    let tab: PCodeBrowserTab

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PCodeBrowserWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = tab.dataStore
        config.applicationNameForUserAgent = PCodeBrowserTab.safariUserAgentSuffix
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = PCodeBrowserWebView(frame: .zero, configuration: config)
        view.offersLinkPeek = false
        view.allowsMagnification = true
        view.navigationDelegate = context.coordinator
        update(view, context: context)
        return view
    }

    func updateNSView(_ view: PCodeBrowserWebView, context: Context) {
        update(view, context: context)
    }

    private func update(_ view: PCodeBrowserWebView, context: Context) {
        context.coordinator.tab = tab
        view.browserTab = tab
        tab.readerWebView = view
        if context.coordinator.shown != article {
            context.coordinator.shown = article
            view.loadHTMLString(article.document, baseURL: article.url)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var tab: PCodeBrowserTab?
        var shown: PCodeBrowserReaderArticle?

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            MainActor.assumeIsolated {
                // Our own document load stays here.
                guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else {
                    decisionHandler(navigationAction.navigationType == .other ? .allow : .cancel)
                    return
                }
                // An in-article anchor scrolls the reader (its base URL is the article's).
                if let shown, PCodeBrowserReaderArticle.isAnchor(url, in: shown.url) {
                    decisionHandler(.allow)
                    return
                }
                decisionHandler(.cancel)
                guard let tab, PCodeBrowserLinkTarget.isWebLink(url) else { return }
                tab.exitReaderMode()
                tab.open(url)
            }
        }
    }
}
