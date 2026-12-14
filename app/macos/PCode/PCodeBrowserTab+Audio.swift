import AppKit
import Foundation
import SwiftUI
import WebKit

/// WebKit's private `_WKMediaMutedState` bits, as `-[WKWebView _mediaMutedState]` reports them
/// and `-_setPageMuted:` takes them. Only the audio bit is ours: the capture bits belong to
/// camera, microphone and screen sharing and must survive a mute toggle.
enum PCodeBrowserAudio {
    static let audioMutedBit: UInt = 1 << 0

    /// The state to hand `_setPageMuted:` so audio is `muted`, keeping the capture bits of `current`.
    static func mutedState(current: UInt, muted: Bool) -> UInt {
        muted ? current | audioMutedBit : current & ~audioMutedBit
    }

    static func isAudioMuted(_ state: UInt) -> Bool { state & audioMutedBit != 0 }

    /// Which speaker the sidebar shows, or nil while the tab is silent and unmuted.
    static func indicatorSymbol(playing: Bool, muted: Bool) -> String? {
        if muted { return "speaker.slash.fill" }
        return playing ? "speaker.wave.2.fill" : nil
    }

    static func toggleTitle(muted: Bool) -> String { muted ? "Unmute Tab" : "Mute Tab" }

    // MARK: Private WebKit API, guarded by responds(to:)

    static let playingAudioKeyPath = "_isPlayingAudio"

    static func canObservePlayingAudio(_ view: WKWebView) -> Bool {
        view.responds(to: NSSelectorFromString(playingAudioKeyPath))
    }

    static func isPlayingAudio(_ view: WKWebView) -> Bool {
        let selector = NSSelectorFromString(playingAudioKeyPath)
        guard view.responds(to: selector), let imp = view.method(for: selector) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: Getter.self)(view, selector).boolValue
    }

    static func mediaMutedState(_ view: WKWebView) -> UInt? {
        let selector = NSSelectorFromString("_mediaMutedState")
        guard view.responds(to: selector), let imp = view.method(for: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> UInt
        return unsafeBitCast(imp, to: Getter.self)(view, selector)
    }

    /// False when this WebKit lacks `_setPageMuted:`, so the caller falls back to muting elements.
    @discardableResult
    static func setPageMuted(_ view: WKWebView, muted: Bool) -> Bool {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard view.responds(to: selector), let imp = view.method(for: selector) else { return false }
        let state = mutedState(current: mediaMutedState(view) ?? 0, muted: muted)
        typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(imp, to: Setter.self)(view, selector, state)
        return true
    }

    /// Fallback without the private API: mutes every media element now and any added later,
    /// tracking only elements Pcode muted so unmuting never unmutes intentionally muted media.
    static func muteElementsJS(_ muted: Bool) -> String {
        """
        const muted = \(muted ? "true" : "false");
        const tracked = (window.__pcodeMutedElements = window.__pcodeMutedElements || new WeakSet());
        const apply = (root) => {
          if (!root || typeof root.querySelectorAll !== 'function') return;
          for (const el of root.querySelectorAll('audio, video')) {
            if (muted) {
              if (!el.muted) { tracked.add(el); el.muted = true; }
            } else if (tracked.has(el)) {
              tracked.delete(el);
              el.muted = false;
            }
          }
          for (const frame of root.querySelectorAll('iframe')) {
            try { if (frame.contentDocument) apply(frame.contentDocument); } catch (_) {}
          }
        };
        apply(document);
        if (window.__pcodeMuteObserver) { window.__pcodeMuteObserver.disconnect(); window.__pcodeMuteObserver = null; }
        if (muted && document.documentElement) {
          window.__pcodeMuteObserver = new MutationObserver(() => apply(document));
          window.__pcodeMuteObserver.observe(document.documentElement, { childList: true, subtree: true });
        }
        return true;
        """
    }
}

/// KVO on WebKit's private `_isPlayingAudio`, which a Swift key path can't name.
final class PCodeBrowserAudioObserver: NSObject {
    private nonisolated(unsafe) static var kvoContext = 0
    private var view: WKWebView?
    private let onChange: (Bool) -> Void

    /// Nil when this WebKit doesn't expose `_isPlayingAudio`.
    init?(view: WKWebView, onChange: @escaping (Bool) -> Void) {
        guard PCodeBrowserAudio.canObservePlayingAudio(view) else { return nil }
        self.view = view
        self.onChange = onChange
        super.init()
        view.addObserver(self, forKeyPath: PCodeBrowserAudio.playingAudioKeyPath, options: [.initial, .new], context: &Self.kvoContext)
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        guard context == &Self.kvoContext else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        guard keyPath == PCodeBrowserAudio.playingAudioKeyPath else { return }
        onChange((change?[.newKey] as? NSNumber)?.boolValue ?? false)
    }

    func invalidate() {
        view?.removeObserver(self, forKeyPath: PCodeBrowserAudio.playingAudioKeyPath, context: &Self.kvoContext)
        view = nil
    }

    deinit { invalidate() }
}

extension PCodeBrowserTab {
    /// Called once a web view exists: watches its audio and re-applies this tab's mute.
    func startAudioTracking(_ view: WKWebView) {
        audioObserver?.invalidate()
        audioObserver = PCodeBrowserAudioObserver(view: view) { [weak self] playing in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.setPlayingAudio(playing) }
            } else {
                Task { @MainActor [weak self] in self?.setPlayingAudio(playing) }
            }
        }
        if isAudioMuted { applyMute(to: view) }
    }

    func stopAudioTracking() {
        audioObserver?.invalidate()
        audioObserver = nil
        isPlayingAudio = false
    }

    private func setPlayingAudio(_ playing: Bool) {
        if isPlayingAudio != playing { isPlayingAudio = playing }
    }

    /// Mutes or unmutes the page. A tab without a web view yet remembers it for when one loads.
    func setAudioMuted(_ muted: Bool) {
        guard isAudioMuted != muted else { return }
        isAudioMuted = muted
        if let view = loadedWebView { applyMute(to: view) }
    }

    func toggleAudioMuted() { setAudioMuted(!isAudioMuted) }

    /// Re-applies audio mute on navigation when using the JS fallback (private `_setPageMuted:`
    /// already persists across navigations on the same WKWebView).
    func reapplyAudioMuteIfNeeded(to view: WKWebView) {
        guard isAudioMuted else { return }
        if PCodeBrowserAudio.setPageMuted(view, muted: true) { return }
        let js = PCodeBrowserAudio.muteElementsJS(true)
        Task { @MainActor in _ = await PCodeBrowserSelection.run(js, in: view) }
    }

    private func applyMute(to view: WKWebView) {
        if PCodeBrowserAudio.setPageMuted(view, muted: isAudioMuted) { return }
        let js = PCodeBrowserAudio.muteElementsJS(isAudioMuted)
        Task { @MainActor in _ = await PCodeBrowserSelection.run(js, in: view) }
    }
}

/// The speaker beside a sidebar tab: shown while the tab plays audio or is muted; a click
/// mutes or unmutes it.
@MainActor
struct PCodeBrowserAudioButton: View {
    @ObservedObject var tab: PCodeBrowserTab
    var size: CGFloat = 10

    var body: some View {
        if let symbol = PCodeBrowserAudio.indicatorSymbol(playing: tab.isPlayingAudio, muted: tab.isAudioMuted) {
            Button { tab.toggleAudioMuted() } label: {
                Image(systemName: symbol)
                    .font(.system(size: size, weight: .medium))
                    .foregroundStyle(tab.isAudioMuted ? Color.secondary : Color.accentColor)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(PCodeBrowserAudio.toggleTitle(muted: tab.isAudioMuted))
            .accessibilityLabel(PCodeBrowserAudio.toggleTitle(muted: tab.isAudioMuted))
        }
    }
}

/// "Mute Tab" / "Unmute Tab" for a tab's context menu, kept current as the tab changes.
@MainActor
struct PCodeBrowserMuteMenuItem: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        Button(PCodeBrowserAudio.toggleTitle(muted: tab.isAudioMuted)) { tab.toggleAudioMuted() }
    }
}
