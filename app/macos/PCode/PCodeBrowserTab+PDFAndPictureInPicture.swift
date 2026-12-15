import AppKit
import Foundation
import PDFKit
import WebKit

extension PCodeBrowserTab {
    // MARK: - PDF and Ask Agent

    /// Whether "Ask Agent About Selection" can go anywhere from this tab.
    var canAskAgent: Bool { !isClosed && onAskAgent != nil }

    /// A new document (or a closed tab): the PDF overlay and passkey banner belong to the old one.
    func resetPageTools() {
        documentSerial += 1
        if pdfDocument != nil { pdfDocument = nil }
        if pdfView != nil { pdfView = nil }
        if passkeyFallbackPrompt != nil { passkeyFallbackPrompt = nil }
        if !passkeyOfferedPageKeys.isEmpty { passkeyOfferedPageKeys.removeAll() }
    }

    /// The text the user selected on screen: in the PDF or the page.
    func selectedText() async -> String? {
        guard !isClosed else { return nil }
        if pdfDocument != nil {
            return PCodeBrowserSelection.normalized(pdfView?.currentSelection?.string)
        }
        guard let view = _webView else { return nil }
        let raw = await PCodeBrowserSelection.run(PCodeBrowserSelection.selectedTextJS, in: view)
        return PCodeBrowserSelection.normalized(raw as? String)
    }

    /// Sends the current selection to the agent. False when there is none or no agent to ask.
    @discardableResult
    func askAgentAboutSelection() async -> Bool {
        guard canAskAgent else { return false }
        return askAgent(about: await selectedText())
    }

    /// Sends `text` (already selected by the caller) to the agent.
    @discardableResult
    func askAgent(about text: String?) -> Bool {
        guard canAskAgent, let onAskAgent, let text = PCodeBrowserSelection.normalized(text) else { return false }
        onAskAgent(text)
        return true
    }

    // MARK: Picture-in-Picture

    /// Enables macOS Picture-in-Picture on `preferences`. `WKWebViewConfiguration.allowsPictureInPictureMediaPlayback`
    /// is iOS-only in the public SDK; on macOS WebKit gates HTML5 video PiP behind the private
    /// `WKPreferences._allowsPictureInPictureMediaPlayback` preference, which defaults to `false`.
    static func enablePictureInPicture(on preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")
        guard preferences.responds(to: selector),
              let imp = preferences.method(for: selector)
        else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(imp, to: Setter.self)(preferences, selector, true)
    }

    static func allowsPictureInPicture(on preferences: WKPreferences) -> Bool {
        let selector = NSSelectorFromString("_allowsPictureInPictureMediaPlayback")
        guard preferences.responds(to: selector),
              let imp = preferences.method(for: selector)
        else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: Getter.self)(preferences, selector).boolValue
    }

    private static func canToggleNativePictureInPicture(in view: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_canTogglePictureInPicture")
        guard view.responds(to: selector),
              let imp = view.method(for: selector)
        else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: Getter.self)(view, selector).boolValue
    }

    private static func toggleNativePictureInPicture(in view: WKWebView) {
        let selector = NSSelectorFromString("_togglePictureInPicture")
        guard view.responds(to: selector),
              let imp = view.method(for: selector)
        else { return }
        typealias Action = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(imp, to: Action.self)(view, selector)
    }

    private static let togglePictureInPictureJS = """
        return await (async () => {
          const videos = [];
          const docs = [];
          const visited = new Set();
          const walk = (root) => {
            if (!root || visited.has(root)) return;
            visited.add(root);
            if (root.nodeType === 9) docs.push(root);
            const elements = root.querySelectorAll ? root.querySelectorAll('*') : [];
            for (const el of elements) {
              const name = el.localName;
              if (name === 'video') videos.push(el);
              if (el.shadowRoot) walk(el.shadowRoot);
              if (name === 'iframe') {
                try {
                  if (el.contentDocument) walk(el.contentDocument);
                } catch (_) {}
              }
            }
          };
          walk(document);
          for (const doc of docs) {
            if (doc.pictureInPictureElement && typeof doc.exitPictureInPicture === 'function') {
              try {
                await doc.exitPictureInPicture();
                return true;
              } catch (_) {}
            }
          }
          for (const v of videos) {
            if (v.webkitPresentationMode === 'picture-in-picture'
                && typeof v.webkitSetPresentationMode === 'function') {
              try {
                v.webkitSetPresentationMode('inline');
                return true;
              } catch (_) {}
            }
          }
          const metrics = (v) => {
            const r = v.getBoundingClientRect();
            const rendered = Math.max(0, r.width) * Math.max(0, r.height);
            const win = v.ownerDocument && v.ownerDocument.defaultView;
            const style = win ? win.getComputedStyle(v) : null;
            const visible = rendered > 0
              && (!style || (style.display !== 'none'
                && style.visibility !== 'hidden'
                && parseFloat(style.opacity || '1') > 0));
            return {
              playing: (!v.paused && !v.ended) ? 1 : 0,
              visible: visible ? 1 : 0,
              area: visible ? rendered : (v.videoWidth * v.videoHeight),
            };
          };
          const candidates = videos
            .filter((v) => v.readyState >= 1 && v.videoWidth > 0 && v.videoHeight > 0 && !v.disablePictureInPicture)
            .map((v) => ({ v, m: metrics(v) }))
            .sort((a, b) => {
              if (a.m.playing !== b.m.playing) return b.m.playing - a.m.playing;
              if (a.m.visible !== b.m.visible) return b.m.visible - a.m.visible;
              return b.m.area - a.m.area;
            })
            .map((entry) => entry.v);
          for (const v of candidates) {
            if (typeof v.requestPictureInPicture === 'function') {
              try {
                await v.requestPictureInPicture();
                return true;
              } catch (_) {
                continue;
              }
            }
            if (typeof v.webkitSupportsPresentationMode === 'function'
                && v.webkitSupportsPresentationMode('picture-in-picture')
                && typeof v.webkitSetPresentationMode === 'function') {
              try {
                v.webkitSetPresentationMode('picture-in-picture');
                return true;
              } catch (_) {}
            }
          }
          return false;
        })();
        """

    /// Toggles Picture-in-Picture on this tab's active video (exiting if active, or entering on
    /// WebKit's active media element / best video element). Returns false when no video can enter PiP.
    @discardableResult
    func togglePictureInPicture() async -> Bool {
        guard let view = loadedWebView, pdfDocument == nil else { return false }
        if isPictureInPictureActive {
            view.closeAllMediaPresentations(completionHandler: nil)
            return true
        }
        if Self.canToggleNativePictureInPicture(in: view) {
            Self.toggleNativePictureInPicture(in: view)
            return true
        }
        if (await PCodeBrowserSelection.run(Self.togglePictureInPictureJS, in: view) as? Bool) == true {
            return true
        }
        // A cross-origin embed (most video players on other sites) is out of the main frame's reach.
        for frame in pictureInPictureVideoSubframes {
            let entered = try? await view.callAsyncJavaScript(
                Self.togglePictureInPictureJS, arguments: [:], in: frame, contentWorld: PCodeBrowserSelection.world)
            if (entered as? Bool) == true { return true }
        }
        return false
    }

    /// After a main-frame load: when it is a PDF, read its cached bytes and show them in PDFKit.
    /// Anything that can't be shown natively (too large, uncached, locked, unreadable) stays in WebKit.
    func loadNativePDFIfNeeded(_ view: WKWebView) async {
        guard !isClosed, pdfDocument == nil, view === _webView, let url = view.url else { return }
        let maxBytes = pdfMaxBytes
        if let response = committedMainFrameResponse {
            guard response.isPDF else { return }
            if response.expectedContentLength > Int64(maxBytes) { return }
        }
        let serial = documentSerial
        let data: Data?
        if url.isFileURL {
            data = await PCodeBrowserPDF.localData(at: url, maxBytes: maxBytes)
        } else {
            let raw = await PCodeBrowserSelection.run(
                PCodeBrowserPDF.loadJS, in: view, arguments: ["maxBytes": maxBytes])
            data = (raw as? String).flatMap { PCodeBrowserPDF.decodeBase64($0, maxBytes: maxBytes) }
        }
        guard serial == documentSerial, !isClosed, view.url == url, let data,
              let document = PCodeBrowserPDF.document(from: data, maxBytes: maxBytes)
        else { return }
        pdfDocument = document
    }
}
