import AppKit
import SwiftUI
import WebKit

/// Tells the address bar when a page has a video worth a Picture-in-Picture button, the way
/// Safari and Arc surface PiP in browser chrome rather than over the video. A small agent-world
/// script in every frame (so cross-origin embeds count too) listens to media events and reports
/// a yes/no per document; nothing is added to the page's DOM.
enum PCodeBrowserVideoWatch {
    static let handlerName = "pcodeVideo"

    /// A frame qualifies while one of its videos is in PiP, or has started (playing or paused
    /// mid-way, not ended) and renders at least 200x112, so thumbnails, tracking pixels and
    /// hidden players don't light the button. Shadow-DOM-only players are not seen.
    static let scriptJS = """
        (() => {
          if (window.__pcodeVideoWatch) return;
          window.__pcodeVideoWatch = true;
          const token = Math.random().toString(36).slice(2) + Date.now().toString(36);
          let sent = false, lastEval = 0, timer = null;
          const post = (hasVideo) => {
            try { window.webkit.messageHandlers.\(handlerName).postMessage({ token, hasVideo }); } catch (_) {}
          };
          const eligible = (v) => {
            if (v.disablePictureInPicture || v.readyState < 1 || !v.videoWidth || !v.videoHeight) return false;
            if (document.pictureInPictureElement === v || v.webkitPresentationMode === 'picture-in-picture') return true;
            if (v.ended || (v.paused && v.currentTime === 0)) return false;
            const r = v.getBoundingClientRect();
            return r.width >= 200 && r.height >= 112;
          };
          const evaluate = () => {
            timer = null;
            lastEval = Date.now();
            const has = Array.prototype.some.call(document.getElementsByTagName('video'), eligible);
            if (has !== sent) { sent = has; post(has); }
          };
          const schedule = () => { if (!timer) timer = setTimeout(evaluate, 150); };
          for (const type of ['loadedmetadata', 'play', 'playing', 'pause', 'ended', 'emptied', 'resize',
                              'enterpictureinpicture', 'leavepictureinpicture', 'webkitpresentationmodechanged']) {
            document.addEventListener(type, schedule, true);
          }
          // Catches layout changes (a player hidden or shrunk) while something plays.
          document.addEventListener('timeupdate', () => { if (Date.now() - lastEval > 2000) schedule(); }, true);
          window.addEventListener('pagehide', () => { if (sent) { sent = false; post(false); } });
          window.addEventListener('pageshow', (e) => { if (e.persisted) schedule(); });
        })();
        """
}

extension PCodeBrowserTab {
    /// Whether the address bar offers the Picture-in-Picture button.
    var showsPictureInPictureButton: Bool {
        pdfDocument == nil && (isPictureInPictureActive || hasPictureInPictureVideo)
    }

    func handleVideoWatchMessage(_ message: WKScriptMessage) {
        guard message.webView === _webView,
              let body = message.body as? [String: Any],
              let token = body["token"] as? String,
              let hasVideo = body["hasVideo"] as? Bool
        else { return }
        if hasVideo {
            pictureInPictureVideoFrames.insert(token)
        } else {
            pictureInPictureVideoFrames.remove(token)
        }
        let next = !pictureInPictureVideoFrames.isEmpty
        if hasPictureInPictureVideo != next { hasPictureInPictureVideo = next }
    }

    func clearPictureInPictureVideos() {
        pictureInPictureVideoFrames.removeAll()
        if hasPictureInPictureVideo { hasPictureInPictureVideo = false }
    }
}

/// The address bar's Picture-in-Picture button: shown while the page has a video, tinted while
/// the video is in PiP, and a click toggles it.
@MainActor
struct PCodeBrowserPictureInPictureButton: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        if tab.showsPictureInPictureButton {
            let active = tab.isPictureInPictureActive
            let title = active ? "Exit Picture in Picture" : "Picture in Picture"
            Button {
                Task { if !(await tab.togglePictureInPicture()) { NSSound.beep() } }
            } label: {
                icon(active: active)
                    .font(.system(size: 11.5, weight: .regular))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PCodeAddressAccessoryButtonStyle())
            .help(title)
            .accessibilityLabel(title)
            .transition(.opacity)
        }
    }

    /// Accent while in PiP, like Safari's active media icons; otherwise the accessory style's grey.
    @ViewBuilder
    private func icon(active: Bool) -> some View {
        if active {
            Image(systemName: "pip.exit").foregroundStyle(Color.accentColor)
        } else {
            Image(systemName: "pip.enter")
        }
    }
}
